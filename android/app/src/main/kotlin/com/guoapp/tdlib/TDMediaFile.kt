package com.guoapp.tdlib

internal fun mediaDownloadRef(media: TGMedia?, preferVideo: Boolean): String? {
    if (media == null) return null
    if (preferVideo) {
        val video = media.video
        if (!video.isNullOrBlank()) return video
    }
    return media.thumb.takeIf { it.isNotBlank() }
}

/** Cached TDLib local ids die when the client restarts. Reuse one only when the remote id still matches. */
internal fun localFileIdReusable(cachedRemote: String, knownRemote: String): Boolean {
    if (cachedRemote.isBlank()) return knownRemote.isBlank()
    return knownRemote.isNotBlank() && knownRemote == cachedRemote
}
