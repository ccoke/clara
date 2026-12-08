/* IndexedDB belongs to this origin. Account data is only mounted after server
 * verification, or after explicit opt-in and a local unlock while disconnected. */
function claraMergeCapsule(base, local, remote) {
  const fields = ['title', 'body', 'eventDate', 'location', 'milestone', 'visibility', 'mediaIds'];
  const merged = {...local};
  const conflicts = [];
  const equal = (a, b) => JSON.stringify(a ?? null) === JSON.stringify(b ?? null);
  for (const field of fields) {
    const source = base[field], mine = local[field], theirs = remote[field];
    if (equal(mine, theirs)) continue;
    if (field === 'visibility' && mine !== 'private' && theirs === 'private') {
      conflicts.push(field);
    } else if (equal(source, mine)) {
      merged[field] = theirs;
    } else if (!equal(source, theirs)) {
      conflicts.push(field);
    }
  }
  return {merged, conflicts};
}

const claraOffline = window.claraOffline = (() => {
  const marker = 'clara-offline-active';
  let database, session, disconnected = false, working, reconnecting, runAgain = false, settings, retryTimer, retries = 0;
  let snapshots = new Map();
  const previewUrls = new Map();
  const draftWrites = new Map();
  const portableFiles = new WeakMap();
  let storesFiles = true;

  function db() {
    if (!globalThis.indexedDB) return Promise.reject(Error('浏览器无法保存离线数据'));
    database ??= new Promise((resolve, reject) => {
      const open = indexedDB.open('clara-workspace', 1);
      open.onupgradeneeded = () => open.result.createObjectStore('records');
      open.onsuccess = () => {
        open.result.onversionchange = () => { open.result.close(); database = undefined; };
        resolve(open.result);
      };
      open.onerror = () => reject(open.error);
      open.onblocked = () => reject(Error('请关闭旧版清来标签页后重试'));
    }).catch(error => { database = undefined; throw error; });
    return database;
  }

  async function transaction(mode, work) {
    const connection = await db();
    return new Promise((resolve, reject) => {
      const tx = connection.transaction('records', mode);
      const request = work(tx.objectStore('records'));
      tx.oncomplete = () => resolve(request?.result);
      tx.onabort = () => reject(tx.error || request?.error || Error('无法保存此设备的数据'));
    });
  }

  const read = key => transaction('readonly', store => store.get(key));
  const put = (key, value) => transaction('readwrite', store => store.put(value, key));
  const remove = key => transaction('readwrite', store => store.delete(key));
  const range = prefix => IDBKeyRange.bound(prefix, prefix + '\uffff');
  const list = prefix => transaction('readonly', store => store.getAll(range(prefix)));
  const key = (kind, id = '', context = session) => context?.scope + '/' + kind + '/' + id;
  const same = context => session === context;
  const authenticatedHeaders = context => ({
    'X-Clara-Expected-User': context.user.id,
    'X-Clara-Expected-Instance': context.instance.instanceId,
    'X-Clara-Expected-History': String(context.instance.historyGeneration),
  });
  const errorText = error => error?.name === 'QuotaExceededError' ? '浏览器空间不足，请清理离线内容或移除大文件' : error?.message || '无法保存此设备的数据';

  async function activate(user, instance) {
    reset();
    if (!instance.instanceId) return;
    session = {user, instance, scope: JSON.stringify([instance.instanceId, user.id])};
    const context = session;
    try {
      const preference = await read(key('settings'));
      if (!same(context)) return;
      if (preference?.secret) localStorage.setItem(marker, context.scope);
      else localStorage.removeItem(marker);
    } catch { /* Online work remains usable when storage is disabled. */ }
  }

  function reset(clearMarker = false) {
    const scope = session?.scope;
    session = undefined;
    snapshots = new Map();
    clearPreviewURLs();
    disconnected = false;
    clearTimeout(retryTimer);
    retries = 0;
    if (clearMarker) {
      try {
        if (!scope || scope === localStorage.getItem(marker)) localStorage.removeItem(marker);
      } catch {}
    }
    document.body.classList.remove('clara-disconnected');
    const banner = document.querySelector('#offline-status');
    if (banner) { banner.hidden = true; banner.textContent = ''; }
  }

  function setDisconnected(value) {
    const changed = disconnected !== value;
    disconnected = value;
    document.body.classList.toggle('clara-disconnected', value);
    const banner = document.querySelector('#offline-status');
    if (banner) {
      banner.hidden = !value;
      banner.replaceChildren();
      if (value) {
        const retry = document.createElement('button');
        retry.type = 'button';
        retry.className = 'text-button';
        retry.textContent = '重新连接';
        retry.onclick = async () => {
          retry.disabled = true;
          await reconnect();
          retry.disabled = false;
          if (disconnected) showToast('暂时无法连接实例');
        };
        banner.append('离线模式 · 修改保存在此设备 ', retry);
      }
    }
    if (changed) window.dispatchEvent(new Event('clara-connectivity'));
  }

  async function deriveSecret(passphrase, salt) {
    const bytes = new TextEncoder().encode(passphrase);
    const material = await crypto.subtle.importKey('raw', bytes, 'PBKDF2', false, ['deriveBits']);
    return Array.from(new Uint8Array(await crypto.subtle.deriveBits({
      name:'PBKDF2', hash:'SHA-256', salt:new Uint8Array(salt), iterations:250000,
    }, material, 256))).join(':');
  }

  async function offerUnlock() {
    if (!globalThis.isSecureContext || !crypto.subtle) return false;
    let preference, scope;
    try {
      scope = localStorage.getItem(marker);
      if (!scope) return false;
      preference = await read(scope + '/settings/');
      if (!preference?.secret) return false;
    } catch { return false; }
    setAuthPage('<section class="card offline-unlock"><h1>打开离线时间线</h1><p class="muted">请输入为此浏览器设置的离线口令。</p><form><label class="field">离线口令<input type="password" required autocomplete="off"></label><p role="alert"></p><div class="actions"><button class="button" type="submit">解锁</button><button class="button secondary" type="button">返回登录</button></div></form></section>');
    const form = document.querySelector('#auth-page form');
    form.querySelector('button[type=button]').onclick = () => void renderLogin();
    form.onsubmit = async event => {
      event.preventDefault();
      const submit = form.querySelector('button[type=submit]');
      if (submit.disabled) return;
      submit.disabled = true;
      try {
        const secret = await deriveSecret(form.querySelector('input').value, preference.salt);
        if (secret !== preference.secret) throw Error('离线口令不正确');
        const saved = await list(scope + '/snapshot/');
        if (!form.isConnected || localStorage.getItem(marker) !== scope) return;
        if (!saved.length) throw Error('此设备上没有已下载的时间线');
        session = {scope, user:preference.user, instance:preference.instance};
        snapshots = new Map(saved.map(item => [item.timeline.id, item]));
        setDisconnected(true);
        state.user = preference.user;
        await openSession({offline:true});
      } catch (error) {
        form.querySelector('[role=alert]').textContent = errorText(error);
      } finally { submit.disabled = false; }
    };
    return true;
  }

  async function readDraft(id) {
    const context = session;
    if (!context) return undefined;
    try {
      const draftKey = key('draft', id, context);
      await draftWrites.get(draftKey)?.catch(() => {});
      const draft = await read(draftKey);
      return same(context) && draft ? {...draft, attachments:draft.attachments.map(restoreAttachment)} : undefined;
    } catch { return undefined; }
  }

  function cloneAttachment(item) {
    const {id, file, uploadId, kind, name, source, importPath, importPayload, error, invalid, offset, transferTotal, transferPhase} = item;
    const previewUrl = item.previewUrl?.startsWith('blob:') ? undefined : item.previewUrl;
    return {id, file, uploadId, kind, name, source, importPath, importPayload, error, invalid, offset, transferTotal, transferPhase, previewUrl};
  }

  function restoreAttachment(item) {
    if (!item.fileParts) return item;
    const {fileParts, fileType, lastModified, ...rest} = item;
    return {...rest, file:new File(fileParts, item.name, {type:fileType, lastModified})};
  }

  async function portableAttachments(attachments, allowPartial) {
    // Some browser storage modes support ArrayBuffer but reject writing Blob.
    // Bound in-memory normalization while retaining text if a large file needs
    // selecting again. The queued operation always requires every local byte.
    let remaining = 64 * 1024 ** 2;
    let partial = false;
    const items = [];
    for (const item of attachments) {
      if (!item.file) { items.push(item); continue; }
      const {file, ...metadata} = item;
      if (file.size > remaining) {
        if (!allowPartial) throw Error('此浏览器无法保存超过 64 MB 的离线附件，请减少文件或联网后保存');
        partial = true;
        items.push({...metadata, error:item.id ? undefined : '重开后需重新选择此文件', invalid:!item.id});
        continue;
      }
      remaining -= file.size;
      if (!portableFiles.has(file)) {
        portableFiles.set(file, (async () => {
          const parts = [];
          for (let offset = 0; offset < file.size; offset += 4 * 1024 ** 2) {
            parts.push(await file.slice(offset, offset + 4 * 1024 ** 2).arrayBuffer());
          }
          return parts;
        })().catch(error => { portableFiles.delete(file); throw error; }));
      }
      items.push({...metadata, fileParts:await portableFiles.get(file), fileType:file.type, lastModified:file.lastModified});
    }
    return {items, partial};
  }

  async function storeAttachments(record, save, allowPartial = false) {
    if (storesFiles || !record.attachments.some(item => item.file)) {
      try { await save(record); return true; }
      catch (error) {
        if (!record.attachments.some(item => item.file) ||
            !(error.name === 'DataCloneError' || /blob|preparing.*file/i.test(error.message))) throw error;
        storesFiles = false;
      }
    }
    const {items, partial} = await portableAttachments(record.attachments, allowPartial);
    await save({...record, attachments:items});
    if (partial) throw Error('草稿文字已保存，部分大文件在重开后需要重新选择');
    return true;
  }

  function writeDraft(id, draft) {
    if (!session) return Promise.resolve(false);
    const draftKey = key('draft', id);
    const copy = {...draft, attachments:draft.attachments.map(cloneAttachment)};
    const pending = (draftWrites.get(draftKey) || Promise.resolve()).catch(() => {}).then(() =>
      storeAttachments(copy, value => put(draftKey, value), true));
    draftWrites.set(draftKey, pending);
    void pending.finally(() => {
      if (draftWrites.get(draftKey) === pending) draftWrites.delete(draftKey);
    }).catch(() => {});
    return pending;
  }

  async function removeDraft(id) {
    if (!session) return;
    const draftKey = key('draft', id);
    await draftWrites.get(draftKey)?.catch(() => {});
    await remove(draftKey).catch(() => {});
  }

  function clearPreviewURLs() {
    for (const url of previewUrls.values()) URL.revokeObjectURL(url);
    previewUrls.clear();
  }

  function previewURL(id) {
    if (!disconnected) return '';
    if (previewUrls.has(id)) return previewUrls.get(id);
    for (const snapshot of snapshots.values()) {
      const preview = snapshot.previews?.[id];
      if (preview?.bytes instanceof ArrayBuffer || preview instanceof Blob) {
        const url = URL.createObjectURL(preview instanceof Blob ? preview : new Blob([preview.bytes], {type:preview.type}));
        previewUrls.set(id, url);
        return url;
      }
    }
    return '';
  }

  async function collectPreviews(items, previous, headers) {
    const ids = [...new Set(items.flatMap(item => item.mediaIds || []))].slice(0, 64);
    const previews = Object.create(null);
    let bytes = 0;
    for (let index = 0; index < ids.length && bytes < 8 * 1024 ** 2; index += 4) {
      const batch = ids.slice(index, index + 4);
      const blobs = await Promise.all(batch.map(async id => {
        if (previous?.[id]?.bytes instanceof ArrayBuffer) return previous[id];
        try {
          const response = await fetch(api + endpoint('/media', id) + '/thumbnail', {headers, cache:'no-store'});
          const size = Number(response.headers.get('Content-Length'));
          if (!response.ok || !response.headers.get('Content-Type')?.startsWith('image/') || !(size > 0 && size <= 512 * 1024)) return null;
          const bytes = await response.arrayBuffer();
          return bytes.byteLength <= 512 * 1024 ? {bytes, type:response.headers.get('Content-Type')} : null;
        } catch { return null; }
      }));
      blobs.forEach((preview, item) => {
        if (preview && bytes + preview.bytes.byteLength <= 8 * 1024 ** 2) {
          bytes += preview.bytes.byteLength;
          previews[batch[item]] = preview;
        }
      });
    }
    return previews;
  }

  async function refreshSnapshot(timeline, context, previous) {
    if (!timeline || !same(context)) throw Error('无法下载该时间线');
    const headers = authenticatedHeaders(context);
    const query = new URLSearchParams({timelineId:timeline.id, metadataOnly:'true'});
    const first = await req('/sync/changes?' + query, {headers, onlineOnly:true, cache:'no-store'});
    const items = [];
    let offset = 0;
    do {
      const params = new URLSearchParams({timelineId:timeline.id, includeDeleted:'true', limit:'100', offset});
      const next = await req('/capsules?' + params, {headers, onlineOnly:true, cache:'no-store'});
      items.push(...next.items);
      offset = next.nextOffset;
    } while (offset != null);
    const reusable = previous?.generation === first.historyGeneration && previous?.revision === first.permissionRevision ? previous.previews : null;
    const previews = await collectPreviews(items, reusable, headers);
    const last = await req('/sync/changes?' + query, {headers, onlineOnly:true, cache:'no-store'});
    if (!same(context)) throw Error('账号已切换');
    if (first.latestCursor !== last.latestCursor || first.historyGeneration !== last.historyGeneration || first.permissionRevision !== last.permissionRevision) {
      throw Error('时间线在下载时发生变化，请重试');
    }
    const snapshot = {timeline, items, previews, time:Date.now(), cursor:last.latestCursor, generation:last.historyGeneration, revision:last.permissionRevision};
    await put(key('snapshot', timeline.id, context), snapshot);
    if (same(context)) { clearPreviewURLs(); snapshots.set(timeline.id, snapshot); }
  }

  function retainLocalDraft(value, base, context) {
    const own = !base || base.authorId === context.user.id;
    return {
      id:value.id,
      title:own || value.title !== base.title ? value.title : '',
      body:own || value.body !== base.body ? value.body : '',
      eventDate:own ? value.eventDate : undefined,
      milestone:own && Boolean(value.milestone),
      location:own ? value.location : null,
      visibility:'private',
    };
  }

  function removeRevokedTimeline(timelineId, context) {
    return transaction('readwrite', store => {
      store.delete(key('snapshot', timelineId, context));
      const queue = store.openCursor(range(key('queue', '', context)));
      queue.onsuccess = () => {
        const cursor = queue.result;
        if (!cursor) return;
        const entry = cursor.value;
        if (entry.operation.timelineId === timelineId) {
          if (entry.phase === 'share') cursor.delete();
          else cursor.update({...entry, base:null, shareId:null, conflict:undefined, dependsOn:null,
            blocked:'时间线已不可访问，只保留本机修改',
            attachments:(entry.attachments || []).filter(item => item.file || item.fileParts).map(item => ({...item, id:undefined})),
            operation:{...entry.operation, capsule:retainLocalDraft(entry.operation.capsule || {}, entry.base, context)}});
        }
        cursor.continue();
      };
      const drafts = store.openCursor(range(key('draft', '', context)));
      drafts.onsuccess = () => {
        const cursor = drafts.result;
        if (!cursor) return;
        const draft = cursor.value;
        if (draft.timelineId === timelineId) {
          cursor.delete();
          const local = retainLocalDraft(draft, draft.base, context);
          if (local.title || local.body || draft.attachments.some(item => item.file || item.fileParts)) {
            const id = 'web-' + clientID();
            store.put({operation:{operationId:id, timelineId, capsuleId:draft.id, capsule:local},
              attachments:draft.attachments.filter(item => item.file || item.fileParts).map(item => ({...item, id:undefined})),
              time:Date.now(), blocked:'时间线已不可访问，只保留本机草稿'}, key('queue', id, context));
          }
        }
        cursor.continue();
      };
    });
  }

  async function reconcile(timelines) {
    const context = session;
    if (!context) return;
    const previous = await list(key('snapshot', '', context));
    if (!same(context)) return;
    snapshots.clear();
    clearPreviewURLs();
    const available = new Map(timelines.filter(item => !item.archived).map(item => [item.id, item]));
    const known = new Set(previous.map(item => item.timeline.id));
    const unavailable = new Set();
    for (const record of await list(key('queue', '', context))) {
      const id = record.operation.timelineId;
      if (!known.has(id) && !available.has(id) && record.base) unavailable.add(id);
    }
    for (const draft of await list(key('draft', '', context))) {
      if (draft.timelineId && !known.has(draft.timelineId) && !available.has(draft.timelineId)) unavailable.add(draft.timelineId);
    }
    if (!same(context)) return;
    for (const id of unavailable) await removeRevokedTimeline(id, context);
    for (const snapshot of previous) {
      const timeline = available.get(snapshot.timeline.id);
      if (!timeline) {
        await removeRevokedTimeline(snapshot.timeline.id, context);
        continue;
      }
      if (snapshot.generation !== context.instance.historyGeneration || snapshot.revision !== context.instance.permissionRevision) {
        await removeRevokedTimeline(snapshot.timeline.id, context);
        try { await refreshSnapshot(timeline, context, snapshot); } catch (error) { if (error.network) throw error; }
      } else {
        const params = new URLSearchParams({timelineId:timeline.id, since:String(snapshot.cursor), metadataOnly:'true'});
        try {
          const metadata = await req('/sync/changes?' + params, {headers:authenticatedHeaders(context), onlineOnly:true, cache:'no-store'});
          if (!same(context)) return;
          if (metadata.resetRequired || metadata.latestCursor !== snapshot.cursor ||
              metadata.historyGeneration !== snapshot.generation || metadata.permissionRevision !== snapshot.revision) {
            await remove(key('snapshot', timeline.id, context));
            await refreshSnapshot(timeline, context, snapshot);
          } else snapshots.set(timeline.id, {...snapshot, timeline});
        } catch (error) {
          if (error.network && same(context)) snapshots.set(timeline.id, {...snapshot, timeline});
        }
      }
      if (!same(context)) return;
    }
  }

  async function queue(operation, {base, attachments = [], draftKey, conflict, shareId} = {}) {
    const context = session;
    if (!context?.instance.offlineIdentityGuard || (!conflict && !snapshots.has(operation.timelineId))) throw Error('请先下载这条时间线以使用离线编辑');
    const record = {operation, base, attachments:attachments.map(cloneAttachment), dependsOn:base?.syncOperationId || null, conflict, shareId, time:Date.now(),
      generation:context.instance.historyGeneration};
    const storageKey = draftKey ? key('draft', draftKey, context) : null;
    if (storageKey) await draftWrites.get(storageKey)?.catch(() => {});
    await storeAttachments(record, value => transaction('readwrite', store => {
      store.put(value, key('queue', operation.operationId, context));
      if (storageKey) store.delete(storageKey);
    }));
    if (same(context)) {
      void refreshRecovery();
      if (!disconnected) void synchronize();
    }
    return record;
  }

  async function effectiveItems(snapshot, context) {
    const items = new Map(snapshot.items.map(item => [item.id, item]));
    const pending = await list(key('queue', '', context));
    if (!same(context)) throw Error('账号已切换');
    for (const entry of pending.sort((a, b) => a.time - b.time)) {
      const op = entry.operation;
      if (op.timelineId !== snapshot.timeline.id || entry.phase === 'share' || entry.conflict || entry.blocked) continue;
      const old = items.get(op.capsuleId);
      if (op.kind === 'save_capsule' || op.kind === 'edit_deleted_capsule') {
        items.set(op.capsuleId, {...old, ...op.capsule, id:op.capsuleId, authorId:old?.authorId || context.user.id,
          createdAt:old?.createdAt || entry.time, version:op.baseVersion, syncPending:true, syncOperationId:op.operationId});
      } else if (old) {
        items.set(old.id, {...old, deleted:op.kind === 'delete_capsule', syncPending:true, syncOperationId:op.operationId});
      }
    }
    return [...items.values()].sort((a, b) => (b.eventDate || '').localeCompare(a.eventDate || '') || b.createdAt - a.createdAt || b.id.localeCompare(a.id));
  }

  async function readOffline(path) {
    const context = session;
    if (!context) throw Error('请先登录');
    const url = new URL(path, location.origin);
    const params = url.searchParams;
    if (url.pathname === '/timelines') return [...snapshots.values()].map(item => item.timeline);
    if (url.pathname === '/notifications') return [];
    if (url.pathname.startsWith('/capsules/')) {
      const parts = url.pathname.split('/');
      const id = decodeURIComponent(parts[2]);
      for (const snapshot of snapshots.values()) {
        const item = (await effectiveItems(snapshot, context)).find(row => row.id === id);
        if (item && parts.length === 3) return item;
      }
    }
    if (url.pathname === '/capsules' || url.pathname === '/search') {
      const snapshot = snapshots.get(params.get('timelineId'));
      if (!snapshot) throw Error('当前时间线尚未下载');
      const trash = params.get('trash') === 'true';
      const query = (params.get('q') || '').toLocaleLowerCase();
      const all = (await effectiveItems(snapshot, context)).filter(item => (
        Boolean(item.deleted) === trash && (trash || params.get('visible') !== 'true' || item.visibility !== 'hidden') &&
        (!query || ([item.title, item.body].some(part => part?.toLocaleLowerCase().includes(query))))
      ));
      const items = params.get('milestones') === 'true' ? all.filter(item => item.milestone) : all;
      const offset = Number(params.get('offset') || 0);
      const limit = Number(params.get('limit') || items.length);
      const next = offset + limit;
      return {items:items.slice(offset, next), total:items.length, milestoneTotal:all.filter(item => item.milestone).length, nextOffset:next < items.length ? next : null};
    }
    throw Error('此操作需要连接实例');
  }

  async function lease(leaseKey, token, release = false) {
    let granted = false;
    await transaction('readwrite', store => {
      const request = store.get(leaseKey);
      request.onsuccess = () => {
        const previous = request.result;
        if (release) {
          if (previous?.token === token) store.delete(leaseKey);
        } else if (!previous || previous.token === token || previous.expires < Date.now()) {
          granted = true;
          store.put({token, expires:Date.now() + 90000}, leaseKey);
        }
      };
    });
    return granted;
  }

  async function withLock(context, task) {
    const lock = key('lock', '', context);
    if (navigator.locks) return navigator.locks.request(lock, task);
    const token = clientID();
    if (!await lease(lock, token)) return;
    const keepAlive = setInterval(() => { void lease(lock, token).catch(() => {}); }, 20000);
    try { return await task(); }
    finally {
      clearInterval(keepAlive);
      await lease(lock, token, true);
    }
  }

  function remapForRemote(record, remote) {
    if (!record.base || !remote || remote.deleted || record.operation.kind !== 'save_capsule' ||
        record.automaticMerge || record.attachments.some(item => !item.id)) return null;
    const result = claraMergeCapsule(record.base, record.operation.capsule, remote);
    if (result.conflicts.length || record.operation.capsule.visibility !== remote.visibility && result.merged.visibility === record.operation.capsule.visibility) return null;
    const attachments = JSON.stringify(result.merged.mediaIds) === JSON.stringify(record.operation.capsule.mediaIds) ? record.attachments : [];
    return {...record, base:remote, attachments, automaticMerge:true, operation:{...record.operation, operationId:'web-' + clientID(),
      baseVersion:remote.version, clearLocation:Boolean(remote.location && !result.merged.location), capsule:result.merged}};
  }

  async function send(record, context) {
    const headers = authenticatedHeaders(context);
    const operation = {...record.operation};
    if (record.attachments.some(item => !item.id && !item.file && !item.fileParts)) throw Error('请重新选择未保存的附件');
    if (record.attachments.length) {
      const ids = [];
      for (const item of record.attachments) {
        if (!same(context)) throw Error('账号已切换');
        ids.push(item.id || (await uploadCapsuleAttachment(restoreAttachment(item), undefined, () => {}, headers)).id);
      }
      operation.capsule = {...operation.capsule, mediaIds:ids};
    }
    if (!same(context)) throw Error('账号已切换');
    const result = await req('/sync/operations', {...json('POST', operation), headers, onlineOnly:true});
    return {...result, capsule:operation.capsule};
  }

  // Acknowledge the old operation and advance its direct dependants atomically.
  function acknowledge(entry, result, context) {
    const op = entry.operation;
    return transaction('readwrite', store => {
      const request = store.getAll(range(key('queue', '', context)));
      request.onsuccess = () => {
        for (const follower of request.result.filter(record => record.dependsOn === op.operationId)) {
          const base = {...follower.base, ...result.capsule, version:result.version, syncPending:false, syncOperationId:null};
          const next = {...follower, dependsOn:null, base, operation:{...follower.operation, baseVersion:result.version}};
          store.put(next, key('queue', next.operation.operationId, context));
          runAgain = true;
        }
        const entryKey = key('queue', op.operationId, context);
        if (entry.shareId && op.capsule?.visibility !== 'private') {
          store.put({operation:op, phase:'share', shareId:entry.shareId, generation:entry.generation, time:Date.now()}, entryKey);
          runAgain = true;
        } else store.delete(entryKey);
      };
    });
  }

  function retryAfterNetwork(context) {
    if (retries >= 2 || disconnected || !same(context)) return;
    clearTimeout(retryTimer);
    const delay = (++retries) * 2000;
    retryTimer = setTimeout(() => { if (same(context) && !disconnected) void synchronize(); }, delay);
  }

  async function replay(context) {
    if (!same(context) || disconnected) return;
    const headers = authenticatedHeaders(context);
    const records = (await list(key('queue', '', context))).sort((a, b) => a.time - b.time);
    if (!records.length) return;
    const timelines = await req('/timelines', {onlineOnly:true, headers, cache:'no-store'});
    const checked = await req('/instance', {onlineOnly:true, cache:'no-store'});
    if (!same(context) || checked.instanceId !== context.instance.instanceId) return;
    const skipped = new Set(), changed = new Set();
    for (const record of records) {
      if (!same(context) || disconnected) break;
      const op = record.operation;
      const entryKey = key('queue', op.operationId, context);
      if (skipped.has(op.capsuleId) || record.dependsOn) continue;
      if (record.blocked || record.conflict) { skipped.add(op.capsuleId); continue; }
      if (checked.historyGeneration !== record.generation || !timelines.some(item => item.id === op.timelineId && canRecord(item))) {
        await put(entryKey, {...record, blocked:'实例历史或时间线权限已变化，可保留本机副本'});
        skipped.add(op.capsuleId);
        continue;
      }
      try {
        if (record.phase === 'share') {
          await req(endpoint('/shares', record.shareId), {...json('PATCH', {addCapsuleIds:[op.capsuleId], requireActive:true}), headers, onlineOnly:true});
          await remove(entryKey);
          if (same(context)) showToast('已加入分享合集');
        } else {
          const result = await send(record, context);
          await acknowledge(record, result, context);
          changed.add(op.timelineId);
        }
        retries = 0;
      } catch (error) {
        if (error.network) { retryAfterNetwork(context); break; }
        if (error.status === 401 || ['offline_account_changed','offline_history_changed'].includes(error.code) || !same(context)) break;
        if (error.status === 409 && record.phase !== 'share') {
          const remote = error.data?.current || null;
          const auto = remapForRemote(record, remote);
          if (auto) {
            // Persist a changed request ID before sending the merged payload.
            await replaceQueue(entryKey, auto, context);
            runAgain = true;
          } else await put(entryKey, {...record, conflict:{remote, message:error.message}});
        } else {
          await put(entryKey, {...record, blocked:error.message});
        }
        skipped.add(op.capsuleId);
      }
    }
    if (!same(context)) return;
    for (const id of changed) {
      const timeline = timelines.find(item => item.id === id);
      if (timeline && snapshots.has(id)) {
        try { await refreshSnapshot(timeline, context, snapshots.get(id)); } catch {}
      }
    }
    if (changed.size && same(context)) await load();
  }

  function replaceQueue(oldKey, record, context) {
    return transaction('readwrite', store => {
      const previousId = oldKey.slice(key('queue', '', context).length);
      const request = store.getAll(range(key('queue', '', context)));
      request.onsuccess = () => {
        for (const follower of request.result.filter(item => item.dependsOn === previousId)) {
          store.put({...follower, dependsOn:record.operation.operationId}, key('queue', follower.operation.operationId, context));
        }
        store.put(record, key('queue', record.operation.operationId, context));
        store.delete(oldKey);
      };
    });
  }

  function synchronize() {
    const context = session;
    if (working) {
      runAgain = true;
      return working;
    }
    if (!context?.instance.offlineIdentityGuard || disconnected) return Promise.resolve();
    working = withLock(context, () => replay(context)).catch(error => {
      if (same(context) && !error.network && error.status !== 401 && !['offline_account_changed','offline_history_changed'].includes(error.code)) {
        showToast(errorText(error));
      }
    }).finally(() => {
      working = null;
      if (settings?.open) void drawSettings(settings);
      void refreshRecovery();
      if (runAgain) { runAgain = false; void synchronize(); }
    });
    return working;
  }

  function reconnect() {
    const context = session;
    if (!context) return Promise.resolve();
    if (reconnecting?.context === context) return reconnecting.promise;
    const promise = verifyConnection(context).finally(() => {
      if (reconnecting?.context === context) reconnecting = null;
    });
    reconnecting = {context, promise};
    return promise;
  }

  async function verifyConnection(context) {
    try {
      const user = await req('/auth/me', {onlineOnly:true, cache:'no-store'});
      const instance = await req('/instance', {onlineOnly:true, cache:'no-store'});
      if (!same(context)) return;
      if (user.id !== context.user.id || instance.instanceId !== context.instance.instanceId) {
        closeSession();
        state.user = user;
        await openSession();
        return;
      }
      const needsRefresh = disconnected || instance.historyGeneration !== context.instance.historyGeneration ||
        instance.permissionRevision !== context.instance.permissionRevision;
      context.instance = instance;
      Object.assign(context.user, user);
      if (needsRefresh) {
        setDisconnected(false);
        await load();
      }
      await synchronize();
    } catch { /* A fetch failure leaves an explicitly unlocked workspace available. */ }
  }

  async function resolveEntry(entry, choice, destination) {
    const context = session;
    if (!context) return;
    const op = entry.operation;
    const entryKey = key('queue', op.operationId, context);
    if (entry.phase === 'share') {
      if (choice === 'retry') {
        await put(entryKey, {...entry, blocked:undefined});
        void synchronize();
        return;
      }
      return remove(entryKey);
    }
    if (choice === 'remote') {
      if (entry.conflict?.remote) {
        await acknowledge({...entry, shareId:undefined}, {version:entry.conflict.remote.version, capsule:entry.conflict.remote}, context);
        void synchronize();
        return;
      }
      return transaction('readwrite', store => {
        const request = store.getAll(range(key('queue', '', context)));
        request.onsuccess = () => {
          const dependants = new Set([op.operationId]);
          for (const follower of request.result.sort((a, b) => a.time - b.time)) {
            if (!dependants.has(follower.dependsOn)) continue;
            dependants.add(follower.operation.operationId);
            store.put({...follower, dependsOn:null, blocked:'前一项变更已取消，可另存本机草稿'}, key('queue', follower.operation.operationId, context));
          }
          store.delete(entryKey);
        };
      });
    }
    if (choice === 'copy') {
      const timeline = state.timelines.find(item => item.id === destination);
      if (!canRecord(timeline)) throw Error('请选择可编辑的目标时间线');
      const id = 'cap_web_' + clientID();
      const draft = {title:op.capsule?.title || entry.base?.title || '', body:op.capsule?.body || entry.base?.body || '',
        eventDate:op.capsule?.eventDate || entry.base?.eventDate || localDate(),
        milestone:Boolean(op.capsule?.milestone), visibility:'private', location:op.capsule?.location || null,
        attachments:entry.attachments.filter(item => item.file || item.fileParts).map(item => ({...restoreAttachment(item), id:undefined, uploadId:'web-' + clientID()})), id};
      if (await readDraft(timeline.id)) throw Error('目标时间线已有新建草稿，请先处理该草稿');
      await writeDraft(timeline.id, draft);
      await resolveEntry(entry, 'remote');
      return;
    }
    const remote = entry.conflict?.remote;
    if (!remote || op.kind !== 'save_capsule' || remote.deleted) throw Error('此版本无法直接合并，可保留本机草稿');
    const result = claraMergeCapsule(entry.base || {}, op.capsule, remote);
    if (op.capsule.visibility !== remote.visibility) {
      result.merged.visibility = [op.capsule.visibility, remote.visibility].includes('private') ? 'private' : 'hidden';
    }
    const attachments = JSON.stringify(result.merged.mediaIds) === JSON.stringify(op.capsule.mediaIds) ? entry.attachments : [];
    const next = {...entry, conflict:undefined, base:remote, attachments, operation:{...op, operationId:'web-' + clientID(),
      baseVersion:remote.version, clearLocation:Boolean(remote.location && !result.merged.location), capsule:result.merged}};
    await replaceQueue(entryKey, next, context);
    void synchronize();
  }

  async function refreshRecovery() {
    const banner = document.querySelector('[data-sync-recovery]');
    const context = session;
    if (!banner || !context?.instance.offlineIdentityGuard) return;
    try {
      const records = await list(key('queue', '', context));
      if (!banner.isConnected || !same(context)) return;
      banner.hidden = !records.length;
      const button = banner.querySelector('button');
      button.textContent = records.some(record => record.conflict || record.blocked)
        ? '处理待同步记录' : `查看待同步记录（${records.length}）`;
    } catch { /* The timeline is still available if browser storage is disabled. */ }
  }

  async function drawSettings(dialog) {
    const context = session;
    const panel = dialog.querySelector('[data-offline-settings]');
    if (!context || !panel) return;
    try {
      const recovery = dialog.hasAttribute('data-recovery-only');
      const [preference, records, estimate] = await Promise.all([
        recovery ? null : read(key('settings')), list(key('queue')),
        recovery ? null : navigator.storage?.estimate?.().catch(() => null),
      ]);
      if (!dialog.open || !same(context)) return;
      const canUnlock = isSecureContext && crypto.subtle && navigator.serviceWorker;
      const options = state.timelines.filter(canRecord).map(timeline => `<option value="${esc(timeline.id)}">${esc(timeline.name)}</option>`).join('');
      const downloadSettings = recovery ? '' : `<p class="muted">${disconnected ? '当前离线。' : '选择要保留在此浏览器的时间线。'}${estimate?.usage ? ' 站点已用 ' + Math.ceil(estimate.usage / 1024 ** 2) + ' MB。' : ''} 浏览器可能清理站点数据。</p>
        ${preference?.secret ? '' : !canUnlock ? '<p class="notice">离线重开需要支持 Service Worker 的浏览器和 HTTPS 或可信本机地址。</p>' : `<form data-unlock-form><label class="field">设置离线口令<input type="password" required minlength="8" autocomplete="new-password"></label><p class="muted">至少 8 个字符，用于离线重开后解锁此账号。</p><button class="button" type="submit">启用离线工作区</button></form>`}
        ${preference?.secret ? state.timelines.filter(timeline => !timeline.archived).map(timeline => {
          const snapshot = snapshots.get(timeline.id);
          return `<div class="offline-timeline"><span>${esc(timeline.name)}${snapshot ? ' · ' + esc(new Date(snapshot.time).toLocaleString('zh-CN')) + ' 下载' : ''}</span>
            <button class="button secondary" type="button" data-download="${esc(timeline.id)}" ${disconnected ? 'disabled' : ''}>${snapshot ? '更新' : '下载'}</button>
            ${snapshot ? `<button class="text-button" type="button" data-remove="${esc(timeline.id)}">移除</button>` : ''}</div>`;
        }).join('') : ''}`;
      panel.innerHTML = `${downloadSettings}<h3>待同步 ${records.length} 项</h3>
        ${records.map((record, index) => `<section class="card offline-item"><strong>${esc(record.operation.capsule?.title || record.base?.title || '胶囊变更')}</strong>
          <p>${esc(record.blocked || record.conflict?.message || (record.phase === 'share' ? '胶囊已保存，等待加入分享合集' : '等待同步'))}</p>
          ${record.conflict?.remote ? `<details><summary>对照本机与实例版本</summary><p class="capsule-text">本机 · ${esc(record.operation.capsule?.title || '')}
${esc(record.operation.capsule?.body || '')}</p><p class="capsule-text">实例 · ${esc(record.conflict.remote.title || '')}
${esc(record.conflict.remote.body || '')}</p></details>` : ''}
          ${record.conflict || record.blocked ? `<div class="actions" data-entry="${index}">
            ${record.phase === 'share' ? '<button class="button secondary" value="retry">重试加入合集</button><button class="text-button" value="remote">取消加入</button>' : `
            ${record.conflict?.remote && !record.conflict.remote.deleted && record.operation.kind === 'save_capsule' ? '<button class="button secondary" value="merge">保留本机改动并合并</button>' : ''}
            <button class="text-button" value="remote">采用实例状态</button>
            ${options ? `<select aria-label="另存到时间线">${options}</select><button class="text-button" value="copy">另存为私密草稿</button>` : ''}`}
          </div>` : ''}</section>`).join('')}
        <div class="actions"><button class="button secondary" type="button" data-sync>${disconnected ? '重新连接' : '立即同步'}</button></div><p role="status" data-feedback></p>`;
      const feedback = panel.querySelector('[data-feedback]');
      const action = async (button, perform) => {
        button.disabled = true;
        try { await perform(); void refreshRecovery(); await drawSettings(dialog); }
        catch (error) { feedback.textContent = errorText(error); button.disabled = false; }
      };
      const form = panel.querySelector('form');
      if (form) form.onsubmit = event => {
        event.preventDefault();
        void action(form.querySelector('button'), async () => {
          const salt = Array.from(crypto.getRandomValues(new Uint8Array(16)));
          const secret = await deriveSecret(form.querySelector('input').value, salt);
          if (!same(context)) return;
          await put(key('settings'), {salt, secret, user:context.user, instance:context.instance});
          localStorage.setItem(marker, context.scope);
          await navigator.serviceWorker.register('/clara-sw.js');
          // Retention is best effort; a browser permission prompt must not block the UI.
          void navigator.storage?.persist?.().catch(() => false);
        });
      };
      for (const button of panel.querySelectorAll('[data-download]')) button.onclick = () => void action(button, () =>
        refreshSnapshot(state.timelines.find(timeline => timeline.id === button.dataset.download), context));
      for (const button of panel.querySelectorAll('[data-remove]')) button.onclick = () => void action(button, async () => {
        await remove(key('snapshot', button.dataset.remove, context));
        snapshots.delete(button.dataset.remove);
      });
      for (const button of panel.querySelectorAll('[data-entry] button')) button.onclick = () => void action(button, () =>
        resolveEntry(records[Number(button.parentElement.dataset.entry)], button.value, button.parentElement.querySelector('select')?.value));
      panel.querySelector('[data-sync]').onclick = () => disconnected ? void reconnect() : void synchronize();
    } catch (error) {
      panel.textContent = errorText(error);
    }
  }

  function openSettings({recoveryOnly = false} = {}) {
    if (!globalThis.indexedDB) {
      showToast('当前浏览器无法保存离线工作区的数据');
      return;
    }
    if (!session?.instance.offlineIdentityGuard) { showToast('请连接支持离线工作区的实例后重试'); return; }
    const title = recoveryOnly ? '待同步记录' : '离线与同步';
    settings = showDialog(`<div class="page-heading"><h2>${title}</h2><form method="dialog"><button class="icon-button" aria-label="关闭">×</button></form></div><div data-offline-settings><p role="status">正在读取…</p></div>`, title);
    settings.toggleAttribute('data-recovery-only', recoveryOnly);
    void drawSettings(settings);
  }

  return {activate, reset, reconcile, offerUnlock, readOffline, readDraft, writeDraft, removeDraft, queue, openSettings, refreshRecovery, synchronize, reconnect,
    setDisconnected, previewURL, async attachmentsFor(id) {
      const context = session;
      if (!context || !id) return null;
      const entry = await read(key('queue', id, context));
      return same(context) && entry?.attachments?.length ? entry.attachments.map(restoreAttachment) : null;
    }, get disconnected() { return disconnected; },
    get availableOffline() { return Boolean(session && snapshots.size); },
    get hasWork() { return Boolean(session && (disconnected || snapshots.size)); },
    canQueue(timelineId, conflict = false) { return Boolean(session?.instance.offlineIdentityGuard && (conflict || snapshots.has(timelineId))); },
    get headers() { return session ? authenticatedHeaders(session) : {}; },
    errorText};
})();
