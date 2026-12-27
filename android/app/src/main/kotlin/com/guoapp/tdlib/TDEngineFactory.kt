package com.guoapp.tdlib

import com.guoapp.tdlib.TDEngine

/** Real TDLib JNI factory when built with `io.github.tdlib-android:core`. */
object TDEngineFactory {
    val available: Boolean = true
    fun make(): TDEngine = TDLibJniEngine()
}
