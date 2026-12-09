package io.github.garth.joseph

import android.app.Activity
import android.content.ContentValues
import android.provider.MediaStore
import android.webkit.CookieManager
import android.webkit.DownloadListener
import android.webkit.URLUtil
import android.widget.Toast
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import kotlin.concurrent.thread

/**
 * Saves a file the server offers as a download into the phone's Downloads.
 *
 * The app fetches it itself. Android's own download manager runs outside
 * the app, so it has neither the app's login nor its trust in the server's
 * private CA.
 */
class Downloads(private val activity: Activity, private val server: Server, private val userAgent: String) :
    DownloadListener {

    override fun onDownloadStart(
        url: String,
        agent: String?,
        disposition: String?,
        type: String?,
        length: Long,
    ) {
        if (server.destination(url) != Destination.APP) return
        // The name is the server's. Given the type as well, Android renames
        // a file the server sends as plain bytes to end in .bin.
        val name = URLUtil.guessFileName(url, disposition, null)
        // The login is read here, on the main thread, before the work moves off it.
        val cookies = CookieManager.getInstance().getCookie(url)

        thread(name = "download") {
            val text = try {
                save(url, name, type, cookies)
                activity.getString(R.string.download_saved, name)
            } catch (_: IOException) {
                activity.getString(R.string.download_failed, name)
            }
            activity.runOnUiThread { Toast.makeText(activity, text, Toast.LENGTH_LONG).show() }
        }
    }

    private fun save(url: String, name: String, type: String?, cookies: String?) {
        val connection = URL(url).openConnection() as HttpURLConnection
        try {
            connection.setRequestProperty("User-Agent", userAgent)
            if (cookies != null) connection.setRequestProperty("Cookie", cookies)
            if (connection.responseCode != HttpURLConnection.HTTP_OK) {
                throw IOException("the server answered ${connection.responseCode}")
            }

            val resolver = activity.contentResolver
            val entry = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, name)
                put(MediaStore.Downloads.MIME_TYPE, type ?: connection.contentType ?: "application/octet-stream")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val target = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, entry)
                ?: throw IOException("Downloads would not take the file")
            try {
                val out = resolver.openOutputStream(target) ?: throw IOException("Downloads would not open the file")
                out.use { connection.inputStream.use { input -> input.copyTo(it) } }
                resolver.update(target, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
            } catch (error: IOException) {
                resolver.delete(target, null, null)
                throw error
            }
        } finally {
            connection.disconnect()
        }
    }
}
