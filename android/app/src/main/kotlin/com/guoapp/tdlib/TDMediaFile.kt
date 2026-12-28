package com.guoapp.tdlib

internal fun mediaDownloadRef(media: TGMedia?, preferVideo: Boolean): String? {
    if (media == null) return null
    if (preferVideo) {
        val video = media.video
        if (!video.isNullOrBlank()) return video
    }
    return media.thumb.takeIf { it.isNotBlank() }
}
