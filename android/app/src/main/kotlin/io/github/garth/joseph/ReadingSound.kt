package io.github.garth.joseph

import android.media.AudioAttributes
import android.media.AudioManager

/**
 * How Android is to treat the sound of a reply read aloud, whichever voice
 * reads it ([Player], [Speech]): as speech on the media volume, the one the
 * volume keys change.
 *
 * It is not USAGE_ASSISTANT, since Android 17 gives assistants a volume of
 * their own, which starts at a third and which the keys do not reach. A
 * reply would then stay quiet however far the user turned the phone up.
 *
 * No other app may record it, as an app that records the screen could.
 */
object ReadingSound {
    const val USAGE = AudioAttributes.USAGE_MEDIA

    /** The volume that goes with USAGE. The volume keys change it while the app is in front. */
    const val STREAM = AudioManager.STREAM_MUSIC

    /**
     * What Android broadcasts that ends a reading: headphones taken out, or
     * out of reach. The sound moves to the phone's speaker, where everyone
     * around would hear it.
     */
    const val ENDS = AudioManager.ACTION_AUDIO_BECOMING_NOISY

    /** Who may record the sound: nobody. */
    const val CAPTURE = AudioAttributes.ALLOW_CAPTURE_BY_NONE

    fun attributes(): AudioAttributes = AudioAttributes.Builder()
        .setUsage(USAGE)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .setAllowedCapturePolicy(CAPTURE)
        .build()
}
