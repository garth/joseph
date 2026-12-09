package io.github.garth.joseph

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import org.json.JSONArray
import org.json.JSONObject
import java.security.SecureRandom

/** A file another app shared. */
data class SharedFile(val uri: Uri, val name: String, val type: String, val size: Long)

/**
 * What another app shared to Joseph: files, text or both. It waits here
 * until a page with a message box takes it (see assets/js/android.js).
 *
 * The id is random and is only ever told to a page of the server's own, so
 * no other page can ask for the files.
 */
class Share(val text: String?, val files: List<SharedFile>) {
    val id: String = ByteArray(16).also { SecureRandom().nextBytes(it) }.joinToString("") { "%02x".format(it) }

    /** The message the page gets. */
    fun message(server: Server): String {
        val list = JSONArray()
        files.forEachIndexed { index, file ->
            list.put(
                JSONObject()
                    .put("url", server.shareUrl(id, index))
                    .put("name", file.name)
                    .put("type", file.type)
                    .put("size", file.size)
            )
        }
        return JSONObject().put("type", "share").put("id", id).put("text", text ?: JSONObject.NULL).put("files", list).toString()
    }

    companion object {
        /**
         * Reads a share out of the intent that brought it, or null when the
         * intent is not a share or holds nothing to take.
         *
         * Only `content:` addresses are taken, and none of the app's own. A
         * `file:` address could name the app's private files, its login
         * among them, and another app must not be able to have those sent.
         */
        fun from(intent: Intent, resolver: ContentResolver, own: String): Share? {
            val streams: List<Uri> = when (intent.action) {
                Intent.ACTION_SEND -> listOfNotNull(intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java))
                Intent.ACTION_SEND_MULTIPLE ->
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
                else -> return null
            }

            val files = streams
                .filter { it.scheme == ContentResolver.SCHEME_CONTENT && it.authority?.startsWith(own) != true }
                .map { describe(it, resolver, intent.type) }

            val text = listOfNotNull(
                intent.getCharSequenceExtra(Intent.EXTRA_SUBJECT)?.toString(),
                intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString(),
            ).map { it.trim() }.filter { it.isNotEmpty() }.distinct().joinToString("\n\n").ifEmpty { null }

            return if (files.isEmpty() && text == null) null else Share(text, files)
        }

        private fun describe(uri: Uri, resolver: ContentResolver, fallback: String?): SharedFile {
            var name: String? = null
            var size = -1L
            try {
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { row ->
                    if (row.moveToFirst()) {
                        val nameAt = row.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        val sizeAt = row.getColumnIndex(OpenableColumns.SIZE)
                        if (nameAt >= 0 && !row.isNull(nameAt)) name = row.getString(nameAt)
                        if (sizeAt >= 0 && !row.isNull(sizeAt)) size = row.getLong(sizeAt)
                    }
                }
            } catch (_: RuntimeException) {
                // A provider that will not say is asked for the bytes all the same.
            }
            val type = resolver.getType(uri) ?: fallback?.takeUnless { "*" in it } ?: "application/octet-stream"
            return SharedFile(uri, name ?: uri.lastPathSegment ?: "file", type, size)
        }
    }
}
