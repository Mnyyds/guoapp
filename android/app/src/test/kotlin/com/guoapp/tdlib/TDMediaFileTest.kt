package com.guoapp.tdlib

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class TDMediaFileTest {
    @Test
    fun thumbnailDownloadUsesPosterInsteadOfFullVideo() {
        val media = TGMedia(
            kind = TGMedia.Kind.video,
            thumb = "tdfile://11?mime=image/jpeg",
            video = "tdfile://99?mime=video/mp4",
        )
        assertEquals("tdfile://11?mime=image/jpeg", mediaDownloadRef(media, preferVideo = false))
        assertEquals("tdfile://99?mime=video/mp4", mediaDownloadRef(media, preferVideo = true))
    }

    @Test
    fun photoDownloadUsesThumb() {
        val media = TGMedia(
            kind = TGMedia.Kind.photo,
            thumb = "tdfile://7?mime=image/jpeg",
        )
        assertEquals("tdfile://7?mime=image/jpeg", mediaDownloadRef(media, preferVideo = false))
        assertEquals("tdfile://7?mime=image/jpeg", mediaDownloadRef(media, preferVideo = true))
    }

    @Test
    fun missingThumbDoesNotFallBackToVideoFile() {
        val media = TGMedia(
            kind = TGMedia.Kind.video,
            thumb = "",
            video = "tdfile://99?mime=video/mp4",
        )
        assertNull(mediaDownloadRef(media, preferVideo = false))
        assertEquals("tdfile://99?mime=video/mp4", mediaDownloadRef(media, preferVideo = true))
    }

    @Test
    fun restartedSessionDoesNotReuseLocalIdWhenRemoteIsMissingOrDifferent() {
        assertEquals(false, localFileIdReusable("remote-a", ""))
        assertEquals(false, localFileIdReusable("remote-a", "remote-b"))
        assertEquals(true, localFileIdReusable("remote-a", "remote-a"))
    }
}
