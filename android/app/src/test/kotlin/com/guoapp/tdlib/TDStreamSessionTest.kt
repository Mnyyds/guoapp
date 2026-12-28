package com.guoapp.tdlib

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertTrue
import org.junit.Test

class TDStreamSessionTest {
    @Test
    fun moovAtEndRequestsTailInsteadOfWaitingForSequentialDownload() = runBlocking {
        val size = 20L * 1024 * 1024
        val source = FakeSource(size)
        val session = TDStreamSession(
            TDFileRef(id = 7, size = size),
            source,
            pollMs = 5L,
            stallTimeoutMs = 400L,
        )
        source.requestDownload(7, 0L, 0L, 32)
        session.read(0L, 1024)
        val tail = size - 1024
        val bytes = session.read(tail, 1024)
        assertTrue(bytes.size == 1024)
        assertTrue(source.requests.any { it.first == tail })
    }

    @Test
    fun firstBytesAreReadableWithoutWaitingForTheWholeFile() = runBlocking {
        val size = 20L * 1024 * 1024
        val source = FakeSource(size)
        val session = TDStreamSession(
            TDFileRef(id = 7, size = size),
            source,
            pollMs = 5L,
            stallTimeoutMs = 400L,
        )
        val started = System.nanoTime()
        val bytes = session.read(0L, 1024)
        val elapsedMs = (System.nanoTime() - started) / 1_000_000
        assertTrue(bytes.size == 1024)
        assertTrue("first bytes took ${elapsedMs}ms", elapsedMs < 500)
        assertTrue(source.filledCount() < size)
    }

    private class FakeSource(private val size: Long) : TDFileStreamSource {
        val requests = ArrayList<Pair<Long, Long>>()
        private val filled = BooleanArray(size.toInt())

        init {
            fill(0L, 1024L * 1024)
        }

        override suspend fun fileState(fileId: Int) = TDFileState(
            size = size,
            expectedSize = size,
            completed = false,
            path = "",
            downloaded = filled.count { it }.toLong(),
        )

        override suspend fun requestDownload(fileId: Int, offset: Long, limit: Long, priority: Int) {
            requests.add(offset to limit)
            val span = if (limit == 0L) 1024L * 1024 else limit
            fill(offset, minOf(span, size - offset))
        }

        override suspend fun downloadedPrefix(fileId: Int, offset: Long): Long {
            var n = 0L
            var i = offset.toInt()
            while (i < filled.size && filled[i]) {
                n++
                i++
            }
            return n
        }

        override suspend fun readPart(fileId: Int, offset: Long, count: Int): ByteArray {
            return ByteArray(count) { 1 }
        }

        override suspend fun cancelDownload(fileId: Int) {}

        fun filledCount(): Long = filled.count { it }.toLong()

        private fun fill(offset: Long, count: Long) {
            val start = offset.toInt().coerceAtLeast(0)
            val end = minOf(filled.size, start + count.toInt())
            for (i in start until end) filled[i] = true
        }
    }
}
