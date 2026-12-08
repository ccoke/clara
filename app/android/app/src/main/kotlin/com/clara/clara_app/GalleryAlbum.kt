package com.clara.clara_app

import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import java.io.File
import java.io.IOException

internal fun writeOriginalToAlbum(context: Context, source: File, name: String, mimeType: String) {
    val extension = name.substringAfterLast('.', "").takeIf {
        it.matches(Regex("[A-Za-z0-9]{1,12}"))
    }
    val stem = (if (extension == null) name else name.substringBeforeLast('.'))
        .map { if (it.code < 32 || it in "/\\:*?\"<>|") '_' else it }
        .joinToString("")
        .take(68).trim(' ', '.').ifBlank { "Clara" }
    val suffix = extension ?: MimeTypeMap.getSingleton().getExtensionFromMimeType(mimeType)
        ?: when (mimeType) {
            "image/avif" -> "avif"
            "image/heic" -> "heic"
            "image/heif" -> "heif"
            "video/quicktime" -> "mov"
            "video/x-matroska" -> "mkv"
            "video/mp2t" -> "mts"
            else -> throw IOException("Unknown media extension")
        }
    val video = mimeType.startsWith("video/")
    val directory = if (video) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
        writeLegacyAlbumFile(context, source, directory, stem, suffix, mimeType)
        return
    }

    val volume = MediaStore.VOLUME_EXTERNAL_PRIMARY
    val collection = if (video) MediaStore.Video.Media.getContentUri(volume)
        else MediaStore.Images.Media.getContentUri(volume)
    val values = ContentValues().apply {
        put(MediaStore.MediaColumns.DISPLAY_NAME, "$stem.$suffix")
        put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
        put(MediaStore.MediaColumns.RELATIVE_PATH, "$directory/Clara")
        put(MediaStore.MediaColumns.IS_PENDING, 1)
    }
    val resolver = context.contentResolver
    val uri = resolver.insert(collection, values) ?: throw IOException("Cannot create album entry")
    try {
        val output = resolver.openOutputStream(uri, "w") ?: throw IOException("Cannot open album entry")
        output.use { stream -> source.inputStream().use { it.copyTo(stream) } }
        val published = resolver.update(uri, ContentValues().apply {
            put(MediaStore.MediaColumns.IS_PENDING, 0)
        }, null, null)
        if (published != 1) throw IOException("Cannot publish album entry")
    } catch (error: Exception) {
        runCatching { resolver.delete(uri, null, null) }
        throw error
    }
}

@Suppress("DEPRECATION")
private fun writeLegacyAlbumFile(
    context: Context, source: File, directory: String, stem: String, suffix: String, mimeType: String,
) {
    val album = File(Environment.getExternalStoragePublicDirectory(directory), "Clara")
    if (!album.mkdirs() && !album.isDirectory) throw IOException("Cannot create album directory")
    var destination = File(album, "$stem.$suffix")
    var duplicate = 1
    while (!destination.createNewFile()) destination = File(album, "$stem (${duplicate++}).$suffix")
    try {
        destination.outputStream().use { stream -> source.inputStream().use { it.copyTo(stream) } }
        MediaScannerConnection.scanFile(context, arrayOf(destination.path), arrayOf(mimeType), null)
    } catch (error: Exception) {
        destination.delete()
        throw error
    }
}
