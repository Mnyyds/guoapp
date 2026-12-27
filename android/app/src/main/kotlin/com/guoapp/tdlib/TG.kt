package com.guoapp.tdlib

data class TGChannel(
    val username: String,
    var title: String = "",
    var avatar: String = "",
    var subscribers: String = "",
    var about: String = "",
    val isAdult: Boolean = false,
    val addedAt: Long = System.currentTimeMillis(),
    var previewUnavailable: String? = null,
    val adBlock: Boolean = true,
) {
    val id get() = username.lowercase()
    val displayName get() = title.ifEmpty { "@$username" }
}

data class TGMedia(
    val kind: Kind,
    val thumb: String,
    val video: String? = null,
    val duration: Int = 0,
    val link: String = "",
    val spoiler: Boolean = false,
) {
    enum class Kind { photo, video, gif }
}

data class TGButton(val text: String, val url: String)

data class TGLinkPreview(
    val site: String,
    val title: String,
    val desc: String,
    val image: String,
    val url: String,
)

data class TGTextLink(val offset: Int, val length: Int, val url: String)

data class TGPost(
    val channel: String,
    val msgId: Int,
    var date: Long = 0,
    var author: String = "",
    var text: String = "",
    var media: List<TGMedia> = emptyList(),
    var links: List<String> = emptyList(),
    var buttons: List<TGButton> = emptyList(),
    var preview: TGLinkPreview? = null,
    var views: String = "",
    var forwardedFrom: String = "",
    var isService: Boolean = false,
    var textLinks: List<TGTextLink> = emptyList(),
) {
    val id get() = channel.lowercase() + "/" + msgId
    val permalink: String
        get() {
            if (channel.startsWith("td-")) {
                val cid = channel.removePrefix("td").toLongOrNull()
                if (cid != null && cid < -1_000_000_000_000L) {
                    return "https://t.me/c/${-1_000_000_000_000L - cid}/$msgId"
                }
            }
            return "https://t.me/$channel/$msgId"
        }
}
