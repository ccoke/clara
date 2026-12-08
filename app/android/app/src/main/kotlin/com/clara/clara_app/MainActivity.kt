package com.clara.clara_app

import android.app.Activity
import android.location.Geocoder
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.MediaStore.Files.FileColumns
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.provider.Settings
import android.util.Size
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodCall
import java.io.File
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.Locale

class UpdateFileProvider : FileProvider()

class MainActivity : FlutterActivity() {
    private var hlsPlayback: AndroidHlsPlayback? = null
    private var backupPicker: MethodChannel.Result? = null
    private val backupDestinations = mutableSetOf<Uri>()
    private var galleryPermissionResult: MethodChannel.Result? = null
    private var albumPermissionResult: MethodChannel.Result? = null
    private var galleryPicker: MethodChannel.Result? = null
    private val gallerySelection = mutableSetOf<Uri>()
    private var locationPermissionResult: MethodChannel.Result? = null
    private var pendingLocation: PendingLocation? = null
    private var pendingUpdateInstall: Pair<Long, MethodChannel.Result>? = null
    private val locationHandler = Handler(Looper.getMainLooper())

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        hlsPlayback = AndroidHlsPlayback(applicationContext, flutterEngine) { it in videoPorts }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clara/video")
            .setMethodCallHandler { call, result ->
                val port = call.arguments as? Int
                if (port == null || port !in 1024..65535) {
                    result.error("video_port", "Invalid video port", null)
                } else {
                    when (call.method) {
                        "openLoopback" -> {
                            val current = ProxySelector.getDefault()
                            if (current !is VideoProxySelector) {
                                ProxySelector.setDefault(VideoProxySelector(current))
                            }
                            videoPorts.add(port)
                            result.success(null)
                        }
                        "closeLoopback" -> {
                            videoPorts.remove(port)
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clara/storage")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getAppFilesDir" -> result.success(filesDir.absolutePath)
                    "getNoBackupFilesDir" -> result.success(noBackupFilesDir.absolutePath)
                    "getAppCacheDir" -> result.success(cacheDir.absolutePath)
                    "pickBackupDestination" -> pickBackupDestination(call.argument<String>("name"), result)
                    "saveBackupFile" -> saveBackupFile(
                        call.argument<String>("destination"),
                        call.argument<String>("path"),
                        result,
                    )
                    "discardBackupDestination" -> discardBackupDestination(
                        call.argument<String>("destination"), result,
                    )
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clara/local_gallery")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "access" -> result.success(galleryAccess())
                    "requestAccess" -> requestGalleryAccess(result)
                    "list" -> listGallery(call, result)
                    "pickSystem" -> pickGalleryDocuments(result, call.argument<Boolean>("imagesOnly") == true)
                    "thumbnail" -> thumbnailGallery(call.argument<String>("id"), call.argument<Int>("size") ?: 256, result)
                    "export" -> exportGallery(call.argument<String>("id"), result)
                    "requestSaveAccess" -> requestAlbumSaveAccess(result)
                    "saveOriginal" -> saveAlbumOriginal(call, result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clara/sharing")
            .setMethodCallHandler { call, result ->
                if (call.method != "openGuestLink") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val url = (call.arguments as? String)?.let(Uri::parse)
                if (url == null || url.scheme !in listOf("http", "https") || url.host.isNullOrEmpty()) {
                    result.error("invalid_share_url", "分享链接无效。", null)
                    return@setMethodCallHandler
                }
                try {
                    val intent = Intent(Intent.ACTION_VIEW, url).addCategory(Intent.CATEGORY_BROWSABLE)
                    startActivity(intent)
                    result.success(null)
                } catch (_: ActivityNotFoundException) {
                    result.error("browser_unavailable", "找不到浏览器，请复制链接后打开。", null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clara/location")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "getCurrentLocation" -> getCurrentLocation(result)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clara/about")
            .setMethodCallHandler { call, result ->
                if (call.method == "installedVersion") {
                    result.success(installedVersion())
                    return@setMethodCallHandler
                }
                val code = when (call.method) {
                    "validateUpdatePackage" -> call.argument<Number>("versionCode")
                    "updateDownloadPath", "installUpdatePackage" -> call.arguments as? Number
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }?.toLong()
                if (code == null || code <= 0) {
                    result.error("invalid_update", "安装包版本无效", null)
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "updateDownloadPath" -> {
                        val file = updatePackage(code, partial = true)
                        if (file.parentFile?.let { it.isDirectory || it.mkdirs() } == true) {
                            result.success(file.absolutePath)
                        } else {
                            result.error("update_storage", "无法创建安装包下载目录", null)
                        }
                    }
                    "validateUpdatePackage" -> validateUpdatePackage(code, call, result)
                    "installUpdatePackage" -> installUpdatePackage(code, result)
                }
            }
    }

    private fun updatePackage(code: Long, partial: Boolean = false): File =
        File(cacheDir, "app-updates/$code${if (partial) ".part" else ""}.apk")

    @Suppress("DEPRECATION")
    private fun matchesInstalledApp(file: File, versionCode: Long): Boolean {
        val modern = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P
        val flags = if (modern) PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES
        val apk = packageManager.getPackageArchiveInfo(file.absolutePath, flags) ?: return false
        if (apk.packageName != packageName) return false
        val installed = packageManager.getPackageInfo(packageName, flags)
        val apkVersion = if (modern) apk.longVersionCode else apk.versionCode.toLong()
        val installedVersion = if (modern) installed.longVersionCode else installed.versionCode.toLong()
        if (apkVersion != versionCode || apkVersion <= installedVersion) return false

        fun signers(info: PackageInfo): Set<Signature> =
            (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.signingInfo?.apkContentsSigners
            else info.signatures)?.toSet().orEmpty()
        val installedSigners = signers(installed)
        return installedSigners.isNotEmpty() && signers(apk) == installedSigners
    }

    private fun validateUpdatePackage(code: Long, call: MethodCall, result: MethodChannel.Result) {
        val size = call.argument<Number>("size")?.toLong()
        val sha256 = call.argument<String>("sha256")
        val complete = call.argument<Boolean>("complete") == true
        updateFiles.execute {
            val file = updatePackage(code, partial = complete)
            val valid = try {
                if (!file.isFile || size != file.length()) {
                    false
                } else {
                    val digest = MessageDigest.getInstance("SHA-256")
                    file.inputStream().use { input ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val count = input.read(buffer)
                            if (count == -1) break
                            digest.update(buffer, 0, count)
                        }
                    }
                    val actual = digest.digest().joinToString("") { "%02x".format(it) }
                    actual.equals(sha256, ignoreCase = true) &&
                        matchesInstalledApp(file, code) &&
                        (!complete || file.renameTo(updatePackage(code)))
                }
            } catch (_: IOException) {
                false
            } catch (_: PackageManager.NameNotFoundException) {
                false
            }
            runOnUiThread { result.success(valid) }
        }
    }

    @Suppress("DEPRECATION")
    private fun installUpdatePackage(code: Long, result: MethodChannel.Result, returning: Boolean = false) {
        val apk = updatePackage(code)
        if (!apk.isFile) {
            result.error("update_missing", "安装包已被清理，请重新下载", null)
            return
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                if (returning || pendingUpdateInstall != null) {
                    result.error("update_permission", "请允许清来安装应用后重试", null)
                    return
                }
                val settings = Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName"))
                startActivityForResult(settings, UPDATE_INSTALL_PERMISSION_REQUEST)
                pendingUpdateInstall = code to result
                return
            }
            val uri = FileProvider.getUriForFile(this, "$packageName.updates", apk)
            startActivity(Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            })
            result.success(null)
        } catch (_: ActivityNotFoundException) {
            result.error("update_installer", "无法打开系统安装器", null)
        } catch (_: SecurityException) {
            result.error("update_installer", "系统未允许清来安装应用", null)
        }
    }

    @Suppress("DEPRECATION")
    private fun installedVersion(): Map<String, Any?> {
        val info = packageManager.getPackageInfo(packageName, 0)
        val code = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
        return mapOf("version" to info.versionName, "versionCode" to code)
    }

    override fun onPause() {
        hlsPlayback?.pause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        hlsPlayback?.resume()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        hlsPlayback?.release()
        hlsPlayback = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private fun getCurrentLocation(result: MethodChannel.Result) {
        if (pendingLocation != null || locationPermissionResult != null) {
            result.error("location_busy", "定位请求正在进行。", null)
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !hasLocationPermission()) {
            locationPermissionResult = result
            requestPermissions(
                arrayOf(
                    "android.permission.ACCESS_FINE_LOCATION",
                    "android.permission.ACCESS_COARSE_LOCATION",
                ),
                LOCATION_PERMISSION_REQUEST,
            )
            return
        }
        startLocation(result)
    }

    private fun hasLocationPermission(): Boolean =
        checkSelfPermission("android.permission.ACCESS_FINE_LOCATION") == PackageManager.PERMISSION_GRANTED ||
            checkSelfPermission("android.permission.ACCESS_COARSE_LOCATION") == PackageManager.PERMISSION_GRANTED

    private fun startLocation(result: MethodChannel.Result) {
        val manager = getSystemService(LOCATION_SERVICE) as LocationManager
        val precise = checkSelfPermission("android.permission.ACCESS_FINE_LOCATION") ==
            PackageManager.PERMISSION_GRANTED
        val providers = listOf("fused", LocationManager.NETWORK_PROVIDER, LocationManager.GPS_PROVIDER)
            .filter { provider ->
                (precise || provider != LocationManager.GPS_PROVIDER) &&
                    runCatching { manager.isProviderEnabled(provider) }.getOrDefault(false)
            }
        if (providers.isEmpty()) {
            result.error("location_disabled", "请检查系统定位服务，或手动输入地点。", null)
            return
        }
        val pending = PendingLocation(result)
        val listener = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                completeLocation(pending, location)
            }

            override fun onProviderEnabled(provider: String) = Unit
            override fun onProviderDisabled(provider: String) = Unit

            @Suppress("DEPRECATION")
            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) = Unit
        }
        pending.listener = listener
        pendingLocation = pending
        pending.timeout = Runnable {
            finishLocation(pending, errorCode = "location_timeout", errorMessage = "获取位置超时，请检查定位服务。")
        }
        locationHandler.postDelayed(pending.timeout!!, LOCATION_TIMEOUT_MS)
        val last = providers.mapNotNull {
            runCatching { manager.getLastKnownLocation(it) }.getOrNull()
        }.filter { System.currentTimeMillis() - it.time in 0..LAST_LOCATION_MAX_AGE_MS }
            .maxByOrNull { it.time }
        if (last != null) {
            completeLocation(pending, last)
            return
        }
        val listening = providers.map { provider ->
            runCatching {
                manager.requestLocationUpdates(provider, 0L, 0f, listener, Looper.getMainLooper())
            }.isSuccess
        }.any { it }
        if (!listening) {
            finishLocation(pending, errorCode = "location_unavailable", errorMessage = "当前设备无法获取位置。")
        }
    }

    private fun completeLocation(pending: PendingLocation, location: Location) {
        if (pendingLocation !== pending || pending.resolving) return
        pending.resolving = true
        pending.listener?.let {
            runCatching { (getSystemService(LOCATION_SERVICE) as LocationManager).removeUpdates(it) }
        }
        pending.listener = null
        pending.timeout?.let(locationHandler::removeCallbacks)
        val coordinates = mapOf<String, Any>(
            "latitude" to location.latitude,
            "longitude" to location.longitude,
        )
        pending.timeout = Runnable { finishLocation(pending, success = coordinates) }
        locationHandler.postDelayed(pending.timeout!!, 1500)
        locationExecutor.execute {
            val label = runCatching {
                if (!Geocoder.isPresent()) null else {
                    @Suppress("DEPRECATION")
                    Geocoder(applicationContext, Locale.getDefault())
                        .getFromLocation(location.latitude, location.longitude, 1)
                        ?.firstOrNull()?.getAddressLine(0)?.trim()?.take(120)
                }
            }.getOrNull()
            runOnUiThread {
                val value = if (label.isNullOrBlank()) coordinates else coordinates + ("label" to label)
                finishLocation(pending, success = value)
            }
        }
    }

    private fun finishLocation(
        pending: PendingLocation,
        success: Map<String, Any>? = null,
        errorCode: String? = null,
        errorMessage: String? = null,
    ) {
        if (pendingLocation !== pending || pending.finished) return
        pending.finished = true
        pendingLocation = null
        pending.timeout?.let(locationHandler::removeCallbacks)
        try {
            pending.listener?.let { (getSystemService(LOCATION_SERVICE) as LocationManager).removeUpdates(it) }
        } catch (_: Exception) {
            // The provider may already have been stopped.
        }
        if (success != null) pending.result.success(success)
        else pending.result.error(errorCode ?: "location_unavailable", errorMessage ?: "无法获取位置。", null)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == LOCATION_PERMISSION_REQUEST) {
            val result = locationPermissionResult ?: return
            locationPermissionResult = null
            if (hasLocationPermission()) startLocation(result)
            else result.error("location_permission", "需要定位权限才能选择地点。", null)
        } else if (requestCode == GALLERY_PERMISSION_REQUEST) {
            galleryPermissionResult?.success(galleryAccess())
            galleryPermissionResult = null
        } else if (requestCode == ALBUM_PERMISSION_REQUEST) {
            val result = albumPermissionResult ?: return
            albumPermissionResult = null
            if (hasAlbumSaveAccess()) result.success(null)
            else result.error("album_permission", "请允许存储权限后再保存到相册。", null)
        }
    }

    private class PendingLocation(val result: MethodChannel.Result) {
        var listener: LocationListener? = null
        var timeout: Runnable? = null
        var finished = false
        var resolving = false
    }

    private fun galleryAccess(): String {
        if (Build.VERSION.SDK_INT >= 33) {
            val images = checkSelfPermission("android.permission.READ_MEDIA_IMAGES") == PackageManager.PERMISSION_GRANTED
            val videos = checkSelfPermission("android.permission.READ_MEDIA_VIDEO") == PackageManager.PERMISSION_GRANTED
            if (images && videos) return "full"
            val selected = Build.VERSION.SDK_INT >= 34 &&
                checkSelfPermission("android.permission.READ_MEDIA_VISUAL_USER_SELECTED") == PackageManager.PERMISSION_GRANTED
            return if (images || videos || selected) "limited" else "denied"
        }
        return if (checkSelfPermission("android.permission.READ_EXTERNAL_STORAGE") == PackageManager.PERMISSION_GRANTED) "full" else "denied"
    }

    private fun requestGalleryAccess(result: MethodChannel.Result) {
        if (galleryAccess() == "full") {
            result.success("full")
            return
        }
        if (galleryPermissionResult != null) {
            result.error("gallery_busy", "媒体权限请求正在进行。", null)
            return
        }
        galleryPermissionResult = result
        val permissions = when {
            Build.VERSION.SDK_INT >= 34 -> arrayOf("android.permission.READ_MEDIA_IMAGES", "android.permission.READ_MEDIA_VIDEO", "android.permission.READ_MEDIA_VISUAL_USER_SELECTED")
            Build.VERSION.SDK_INT >= 33 -> arrayOf("android.permission.READ_MEDIA_IMAGES", "android.permission.READ_MEDIA_VIDEO")
            else -> arrayOf("android.permission.READ_EXTERNAL_STORAGE")
        }
        requestPermissions(permissions, GALLERY_PERMISSION_REQUEST)
    }

    private fun listGallery(call: MethodCall, result: MethodChannel.Result) {
        if (galleryAccess() == "denied") {
            result.error("gallery_permission", "需要访问照片和视频权限。", null)
            return
        }
        val kind = call.argument<String>("kind") ?: "all"
        val offset = (call.argument<Int>("offset") ?: 0).coerceAtLeast(0)
        val limit = (call.argument<Int>("limit") ?: 72).coerceIn(1, 300)
        galleryFiles.execute {
            try {
                val collection = MediaStore.Files.getContentUri("external")
                val projection = mutableListOf(
                    FileColumns._ID, FileColumns.MEDIA_TYPE, FileColumns.DISPLAY_NAME, FileColumns.DURATION,
                )
                if (Build.VERSION.SDK_INT >= 29) projection.add(FileColumns.VOLUME_NAME)
                val image = FileColumns.MEDIA_TYPE_IMAGE.toString()
                val video = FileColumns.MEDIA_TYPE_VIDEO.toString()
                val types = when (kind) {
                    "image" -> arrayOf(image)
                    "video" -> arrayOf(video)
                    else -> arrayOf(image, video)
                }
                val where = "${FileColumns.MEDIA_TYPE} IN (${types.joinToString(",") { "?" }})"
                val sort = "${FileColumns.DATE_ADDED} DESC, ${FileColumns._ID} DESC"
                val cursor = if (Build.VERSION.SDK_INT >= 26) {
                    val args = Bundle().apply {
                        putString(ContentResolver.QUERY_ARG_SQL_SELECTION, where)
                        putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, types)
                        putString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER, sort)
                        putInt(ContentResolver.QUERY_ARG_OFFSET, offset)
                        putInt(ContentResolver.QUERY_ARG_LIMIT, limit)
                    }
                    contentResolver.query(collection, projection.toTypedArray(), args, null)
                } else {
                    contentResolver.query(collection, projection.toTypedArray(), where, types, sort)
                }
                val items = cursor?.use {
                    buildList {
                        if (Build.VERSION.SDK_INT < 26 && offset > 0) it.moveToPosition(offset - 1)
                        while (size < limit && it.moveToNext()) {
                            val isVideo = it.getInt(1) == FileColumns.MEDIA_TYPE_VIDEO
                            val volume = if (Build.VERSION.SDK_INT >= 29) it.getString(4) ?: "external" else "external"
                            val base = if (isVideo) {
                                MediaStore.Video.Media.getContentUri(volume)
                            } else {
                                MediaStore.Images.Media.getContentUri(volume)
                            }
                            add(mapOf(
                                "id" to ContentUris.withAppendedId(base, it.getLong(0)).toString(),
                                "name" to (it.getString(2) ?: if (isVideo) "视频" else "照片"),
                                "kind" to if (isVideo) "video" else "image",
                                "durationMs" to if (it.isNull(3)) 0L else it.getLong(3),
                            ))
                        }
                    }
                } ?: emptyList()
                runOnUiThread { result.success(items) }
            } catch (error: Exception) {
                runOnUiThread { result.error("gallery_list", "无法读取本机媒体。", error.message) }
            }
        }
    }

    private fun parseGalleryUri(value: String?): Uri? = value?.let(Uri::parse)?.takeIf { uri ->
        val path = uri.pathSegments
        uri.scheme == "content" && uri.authority == MediaStore.AUTHORITY &&
            path.size == 4 && (path[1] == "images" || path[1] == "video") &&
            path[2] == "media" && path[3].toLongOrNull() != null
    }

    private fun usableGalleryUri(id: String?): Uri? {
        val selected = id?.let(Uri::parse)
        if (selected != null && selected in gallerySelection) return selected
        return parseGalleryUri(id)?.takeIf { galleryAccess() != "denied" }
    }

    private fun thumbnailGallery(id: String?, size: Int, result: MethodChannel.Result) {
        val uri = usableGalleryUri(id)
        if (uri == null) {
            result.error("gallery_thumbnail", "素材不可用。", null)
            return
        }
        galleryThumbnails.execute {
            try {
                val maxSize = size.coerceIn(64, 1200)
                val bitmap = galleryBitmap(uri, maxSize) ?: throw IOException("thumbnail unavailable")
                val bytes = try {
                    ByteArrayOutputStream().use { output ->
                        if (!bitmap.compress(Bitmap.CompressFormat.JPEG, 85, output)) {
                            throw IOException("thumbnail unavailable")
                        }
                        output.toByteArray()
                    }
                } finally {
                    bitmap.recycle()
                }
                runOnUiThread { result.success(bytes) }
            } catch (error: Exception) {
                runOnUiThread { result.error("gallery_thumbnail", "无法读取素材缩略图。", error.message) }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun galleryBitmap(uri: Uri, size: Int): Bitmap? {
        if (Build.VERSION.SDK_INT >= 29) {
            return contentResolver.loadThumbnail(uri, Size(size, size), null)
        }
        if (parseGalleryUri(uri.toString()) == null) return null
        if (uri.pathSegments[1] == "video") {
            return MediaStore.Video.Thumbnails.getThumbnail(
                contentResolver, ContentUris.parseId(uri), MediaStore.Video.Thumbnails.MINI_KIND, null,
            )
        }
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, options) }
        var sample = 1
        while (maxOf(options.outWidth, options.outHeight) / (sample * 2) >= size) sample *= 2
        options.inJustDecodeBounds = false
        options.inSampleSize = sample
        return contentResolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, options) }
    }

    private fun hasAlbumSaveAccess() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q ||
        checkSelfPermission(android.Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED

    private fun requestAlbumSaveAccess(result: MethodChannel.Result) {
        if (hasAlbumSaveAccess()) {
            result.success(null)
        } else if (albumPermissionResult != null) {
            result.error("album_busy", "正在请求相册保存权限。", null)
        } else {
            albumPermissionResult = result
            requestPermissions(
                arrayOf(android.Manifest.permission.WRITE_EXTERNAL_STORAGE),
                ALBUM_PERMISSION_REQUEST,
            )
        }
    }

    private fun saveAlbumOriginal(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        val mimeType = call.argument<String>("mimeType")
        if (path == null || mimeType == null ||
            !(mimeType.startsWith("image/") || mimeType.startsWith("video/"))) {
            result.error("album_format", "此原素材格式无法保存到相册。", null)
            return
        }
        if (!hasAlbumSaveAccess()) {
            result.error("album_permission", "请允许存储权限后再保存到相册。", null)
            return
        }
        val name = call.argument<String>("name").orEmpty()
        galleryFiles.execute {
            try {
                val file = File(path).canonicalFile
                val parent = file.parentFile ?: throw IOException("Missing album staging directory")
                if (parent.parentFile != cacheDir.canonicalFile ||
                    !parent.name.startsWith("clara-album-") ||
                    file.name != "original" || !file.isFile || file.length() <= 0) {
                    throw IOException("Invalid album staging file")
                }
                writeOriginalToAlbum(this, file, name, mimeType)
                runOnUiThread { result.success(null) }
            } catch (_: Exception) {
                runOnUiThread {
                    result.error("album_save", "无法写入手机相册，请检查存储空间后重试。", null)
                }
            }
        }
    }

    private fun exportGallery(id: String?, result: MethodChannel.Result) {
        val uri = usableGalleryUri(id)
        if (uri == null) {
            result.error("gallery_export", "素材不可用。", null)
            return
        }
        galleryFiles.execute {
            try {
                val name = contentResolver.query(
                    uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null,
                )?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "media"
                val mimeExtension = android.webkit.MimeTypeMap.getSingleton()
                    .getExtensionFromMimeType(contentResolver.getType(uri))
                val extension = name.substringAfterLast('.', "")
                    .takeIf { it.matches(Regex("[A-Za-z0-9]{1,12}")) } ?: mimeExtension ?: "bin"
                val destination = File.createTempFile("clara-gallery-", ".$extension", cacheDir)
                try {
                    val stream = contentResolver.openInputStream(uri) ?: throw IOException("media unavailable")
                    stream.use { input -> destination.outputStream().use { input.copyTo(it) } }
                } catch (error: Exception) {
                    destination.delete()
                    throw error
                }
                runOnUiThread { result.success(mapOf("path" to destination.absolutePath, "name" to name)) }
            } catch (error: Exception) {
                runOnUiThread { result.error("gallery_export", "无法读取素材文件。", error.message) }
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun pickGalleryDocuments(result: MethodChannel.Result, imagesOnly: Boolean) {
        if (galleryPicker != null) {
            result.error("gallery_busy", "已经在选择素材。", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = if (imagesOnly) "image/*" else "*/*"
            if (!imagesOnly) putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            galleryPicker = result
            startActivityForResult(intent, GALLERY_DOCUMENT_REQUEST)
        } catch (_: ActivityNotFoundException) {
            galleryPicker = null
            result.error("gallery_picker", "无法打开系统素材选择器。", null)
        }
    }

    private fun galleryDocumentsResult(resultCode: Int, data: Intent?) {
        val result = galleryPicker ?: return
        galleryPicker = null
        if (resultCode != Activity.RESULT_OK || data == null) {
            result.success(null)
            return
        }
        val uris = buildSet {
            data.clipData?.let { clip ->
                for (index in 0 until clip.itemCount) {
                    clip.getItemAt(index).uri?.takeIf { it.scheme == "content" }?.let { add(it) }
                }
            }
            data.data?.takeIf { it.scheme == "content" }?.let { add(it) }
        }
        gallerySelection.addAll(uris)
        galleryThumbnails.execute {
            val items = uris.map { uri ->
                val type = runCatching { contentResolver.getType(uri) }.getOrNull()
                val name = runCatching {
                    contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                        ?.use { if (it.moveToFirst()) it.getString(0) else null }
                }.getOrNull()
                val extension = name.orEmpty().substringAfterLast('.', "").lowercase(Locale.ROOT)
                val nameType = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
                val isVideo = type?.startsWith("video/") == true || nameType?.startsWith("video/") == true
                mapOf(
                    "id" to uri.toString(),
                    "name" to (name ?: "素材"),
                    "kind" to if (isVideo) "video" else "image",
                )
            }
            runOnUiThread { result.success(items) }
        }
    }

    private fun pickBackupDestination(name: String?, result: MethodChannel.Result) {
        if (backupPicker != null || backupDestinations.isNotEmpty()) {
            result.error("backup_busy", "已有备份正在保存。", null)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "application/gzip"
            putExtra(Intent.EXTRA_TITLE, name ?: "clara-backup.tar.gz")
        }
        try {
            backupPicker = result
            @Suppress("DEPRECATION")
            startActivityForResult(intent, BACKUP_REQUEST)
        } catch (_: Exception) {
            backupPicker = null
            result.error("backup_picker", "无法打开系统文件选择器。", null)
        }
    }

    @Deprecated("Activity result is delivered by FlutterActivity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == UPDATE_INSTALL_PERMISSION_REQUEST) {
            val (code, result) = pendingUpdateInstall ?: return
            pendingUpdateInstall = null
            installUpdatePackage(code, result, returning = true)
            return
        }
        if (requestCode == GALLERY_DOCUMENT_REQUEST) {
            galleryDocumentsResult(resultCode, data)
            return
        }
        if (requestCode != BACKUP_REQUEST) return
        val result = backupPicker ?: return
        backupPicker = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri != null && uri.scheme == "content") {
            backupDestinations.add(uri)
            result.success(uri.toString())
        } else {
            result.success(null)
        }
    }

    private fun saveBackupFile(destination: String?, path: String?, result: MethodChannel.Result) {
        val uri = destination?.let(Uri::parse)
        if (uri == null || uri !in backupDestinations || path == null) {
            result.error("backup_destination", "备份保存位置不可用。", null)
            return
        }
        Thread {
            try {
                val source = File(path).canonicalFile
                val root = cacheDir.canonicalPath + File.separator
                if (!source.path.startsWith(root) || !source.isFile) {
                    throw IllegalArgumentException("Invalid cache file")
                }
                val output = contentResolver.openOutputStream(uri, "wt")
                    ?: throw IllegalStateException("Cannot open backup destination")
                output.use { stream -> source.inputStream().use { it.copyTo(stream) } }
                runOnUiThread {
                    backupDestinations.remove(uri)
                    result.success(null)
                }
            } catch (_: Exception) {
                runOnUiThread { result.error("backup_save", "无法写入所选备份文件。", null) }
            }
        }.start()
    }

    private fun discardBackupDestination(destination: String?, result: MethodChannel.Result) {
        val uri = destination?.let(Uri::parse)
        if (uri == null || !backupDestinations.remove(uri)) {
            result.success(null)
            return
        }
        Thread {
            try {
                DocumentsContract.deleteDocument(contentResolver, uri)
            } catch (_: Exception) {
                // A storage provider may not support deleting incomplete files.
            }
            runOnUiThread { result.success(null) }
        }.start()
    }

    // Android inherits Wi-Fi HTTP proxy settings even for the native player.
    private class VideoProxySelector(private val system: ProxySelector?) : ProxySelector() {
        override fun select(uri: URI): List<Proxy> =
            if (uri.scheme == "http" && uri.host == "127.0.0.1" && uri.port in videoPorts) {
                listOf(Proxy.NO_PROXY)
            } else {
                system?.select(uri) ?: listOf(Proxy.NO_PROXY)
            }

        override fun connectFailed(uri: URI, address: SocketAddress, error: IOException) {
            system?.connectFailed(uri, address, error)
        }
    }

    private companion object {
        val galleryThumbnails = Executors.newFixedThreadPool(3)
        val galleryFiles = Executors.newSingleThreadExecutor()
        val locationExecutor = Executors.newSingleThreadExecutor()
        val updateFiles = Executors.newSingleThreadExecutor()
        val videoPorts = ConcurrentHashMap.newKeySet<Int>()
        const val BACKUP_REQUEST = 6317
        const val GALLERY_PERMISSION_REQUEST = 6318
        const val LOCATION_PERMISSION_REQUEST = 6319
        const val GALLERY_DOCUMENT_REQUEST = 6320
        const val ALBUM_PERMISSION_REQUEST = 6321
        const val UPDATE_INSTALL_PERMISSION_REQUEST = 6322
        const val LOCATION_TIMEOUT_MS = 10_000L
        const val LAST_LOCATION_MAX_AGE_MS = 120_000L
    }
}
