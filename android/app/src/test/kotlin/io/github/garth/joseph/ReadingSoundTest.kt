package io.github.garth.joseph

import android.media.AudioAttributes
import android.media.AudioManager
import org.junit.Assert.assertEquals
import org.junit.Test

class ReadingSoundTest {
    // USAGE_ASSISTANT would put the voice on a volume of its own on Android 17,
    // which the volume keys do not change.
    @Test
    fun repliesAreReadAtTheVolumeTheKeysChange() {
        assertEquals(AudioAttributes.USAGE_MEDIA, ReadingSound.USAGE)
        assertEquals(AudioManager.STREAM_MUSIC, ReadingSound.STREAM)
    }

    @Test
    fun noOtherAppMayRecordWhatIsRead() {
        assertEquals(AudioAttributes.ALLOW_CAPTURE_BY_NONE, ReadingSound.CAPTURE)
    }

    @Test
    fun aReadingEndsWhenHeadphonesAreTakenOut() {
        assertEquals(AudioManager.ACTION_AUDIO_BECOMING_NOISY, ReadingSound.ENDS)
    }
}
