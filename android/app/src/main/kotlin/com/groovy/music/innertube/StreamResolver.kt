package com.groovy.music.innertube

import android.content.Context
import android.os.SystemClock
import android.util.Log
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import org.schabi.newpipe.extractor.MediaFormat
import org.schabi.newpipe.extractor.NewPipe
import org.schabi.newpipe.extractor.ServiceList
import org.schabi.newpipe.extractor.downloader.Downloader
import org.schabi.newpipe.extractor.downloader.Request
import org.schabi.newpipe.extractor.downloader.Response
import org.schabi.newpipe.extractor.stream.AudioStream
import org.schabi.newpipe.extractor.stream.DeliveryMethod
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

object StreamResolver {

    private const val TAG = "GroovyStream"
    private const val NEXT_ENDPOINT = "/youtubei/v1/next"
    private const val EMPTY_NEXT_RESPONSE =
        """{"responseContext":{},"contents":{},"currentVideoEndpoint":{},"trackingParams":""}"""
    private const val INNERTUBEX_ATTEMPTS = 3
    private const val EXTRACTION_ATTEMPTS = 2
    private const val EXTRACTION_RETRY_MS = 500L
    private const val CACHE_TTL_MS = 4 * 60 * 60 * 1000L
    private const val AUTH_BOUNDARY_BYTES = 1024L * 1024L
    private const val PROBE_READ_BYTES = 16L * 1024L

    data class ResolvedStream(
        val url: String,
        val headers: Map<String, String>,
        val ext: String,
        val resolvedAtMs: Long = SystemClock.elapsedRealtime(),
    ) {
        fun toJsonString(): String {
            val headersJson = JSONObject()
            headers.forEach { (k, v) -> headersJson.put(k, v) }
            return JSONObject().apply {
                put("url", url)
                put("headers", headersJson)
                put("ext", ext)
            }.toString()
        }
    }

    private enum class Probe { OK, REFUSED, UNREACHABLE }

    private val initialized = AtomicBoolean(false)
    private val newPipeLock = Mutex()
    private val inFlight = ConcurrentHashMap<String, Deferred<ResolvedStream>>()
    private val recent = ConcurrentHashMap<String, ResolvedStream>()
    private val resolverScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val prober by lazy {
        Http.client.newBuilder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.SECONDS)
            .build()
    }

    fun init(context: Context) {
        if (!initialized.compareAndSet(false, true)) return
        InnerTubeXResolver.init(context)
        runCatching {
            NewPipe.init(OkHttpDownloader())
        }.onFailure {
            Log.w(TAG, "NewPipe init failed: ${it.message}")
        }
    }

    suspend fun resolveJson(videoId: String, forceRefresh: Boolean = false): String {
        val stream = resolve(videoId, forceRefresh)
        return stream.toJsonString()
    }

    suspend fun resolve(videoId: String, forceRefresh: Boolean = false): ResolvedStream {
        if (!forceRefresh) {
            recent[videoId]?.let { cached ->
                if (SystemClock.elapsedRealtime() - cached.resolvedAtMs < CACHE_TTL_MS) {
                    return cached
                }
                recent.remove(videoId, cached)
            }
        } else {
            recent.remove(videoId)
        }
        val stream = coalescedResolve(videoId)
        recent[videoId] = stream
        return stream
    }

    private suspend fun coalescedResolve(videoId: String): ResolvedStream {
        inFlight[videoId]?.let { return it.await() }
        val walk = resolverScope.async(start = CoroutineStart.LAZY) {
            resolveUncached(videoId)
        }
        val running = inFlight.putIfAbsent(videoId, walk)
        if (running != null) {
            walk.cancel()
            return running.await()
        }
        walk.invokeOnCompletion { inFlight.remove(videoId, walk) }
        walk.start()
        return walk.await()
    }

    private suspend fun resolveUncached(videoId: String): ResolvedStream {
        val start = SystemClock.elapsedRealtime()
        val itx = innerTubeXStream(videoId)
        if (itx != null) {
            Log.d(TAG, "TIMING $videoId resolved via InnerTubeX in ${SystemClock.elapsedRealtime() - start}ms")
            return itx
        }
        Log.w(TAG, "InnerTubeX found no usable stream for $videoId; falling back to NewPipeExtractor")
        val np = newPipeStream(videoId)
        Log.d(TAG, "TIMING $videoId resolved via NewPipe in ${SystemClock.elapsedRealtime() - start}ms")
        return np
    }

    private suspend fun innerTubeXStream(videoId: String): ResolvedStream? {
        val skip = mutableSetOf<String>()
        repeat(INNERTUBEX_ATTEMPTS) {
            val found = try {
                InnerTubeXResolver.extract(videoId, skip)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "InnerTubeX failed for $videoId: ${e.javaClass.simpleName}: ${e.message}")
                return null
            } ?: return null

            val verdict = withContext(Dispatchers.IO) { probe(found.url, found.headers) }
            if (verdict == Probe.OK) {
                return ResolvedStream(
                    url = found.url,
                    headers = found.headers,
                    ext = extFromMime(found.mimeType),
                )
            }
            Log.w(TAG, "InnerTubeX ${found.profileId} probe=$verdict for $videoId")
            InnerTubeXResolver.exclude(videoId, found.profileId)
            skip += found.profileId
        }
        return null
    }

    private suspend fun newPipeStream(videoId: String): ResolvedStream {
        var failure: Exception? = null
        repeat(EXTRACTION_ATTEMPTS) { attempt ->
            if (attempt > 0) delay(EXTRACTION_RETRY_MS * attempt)
            try {
                return extractWithNewPipe(videoId)
            } catch (e: CancellationException) {
                throw e
            } catch (e: LinkageError) {
                throw IOException("NewPipeExtractor cannot run on this device: $e", e)
            } catch (e: Exception) {
                Log.w(TAG, "NewPipe attempt ${attempt + 1} failed for $videoId: ${e.message}")
                failure = e
            }
        }
        throw failure ?: IllegalStateException("No audio streams found for $videoId")
    }

    private suspend fun extractWithNewPipe(videoId: String): ResolvedStream = withContext(Dispatchers.IO) {
        newPipeLock.withLock {
            val extractor = ServiceList.YouTube.getStreamExtractor("https://www.youtube.com/watch?v=$videoId")
            extractor.fetchPage()
            val streams = extractor.audioStreams
                .filter { it.deliveryMethod == DeliveryMethod.PROGRESSIVE_HTTP }
            val best: AudioStream = streams
                .filter { it.format == MediaFormat.M4A || it.format == MediaFormat.WEBMA || it.format == MediaFormat.OPUS }
                .maxByOrNull { it.averageBitrate }
                ?: streams.maxByOrNull { it.averageBitrate }
                ?: throw IllegalStateException("No progressive audio streams for $videoId")

            val ext = when (best.format) {
                MediaFormat.M4A -> "mp4"
                MediaFormat.WEBMA, MediaFormat.OPUS -> "webm"
                else -> "mp4"
            }
            ResolvedStream(
                url = best.content,
                headers = mapOf(
                    "User-Agent" to DEFAULT_UA,
                    "Origin" to "https://www.youtube.com",
                    "Referer" to "https://www.youtube.com/",
                ),
                ext = ext,
            )
        }
    }

    private fun probe(url: String, headers: Map<String, String>): Probe {
        val length = url.toHttpUrlOrNull()?.queryParameter("clen")?.toLongOrNull()
        val start = if (length != null && length > AUTH_BOUNDARY_BYTES + PROBE_READ_BYTES) AUTH_BOUNDARY_BYTES else 0L
        val end = if (length != null) minOf(start + 262_144L, length) - 1 else start + 262_144L - 1
        val range = "bytes=$start-$end"

        val builder = okhttp3.Request.Builder().url(url).header("Range", range)
        headers.forEach { (k, v) -> builder.header(k, v) }

        return try {
            prober.newCall(builder.build()).execute().use { response ->
                val contentType = response.header("Content-Type")
                when {
                    response.code in setOf(403, 404, 410) -> Probe.REFUSED
                    response.code !in 200..299 && response.code != 416 -> Probe.UNREACHABLE
                    contentType?.startsWith("audio/") != true -> Probe.REFUSED
                    response.body?.source()?.request(PROBE_READ_BYTES) != true -> Probe.UNREACHABLE
                    else -> Probe.OK
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "probe failed: ${e.message}")
            Probe.UNREACHABLE
        }
    }

    private fun extFromMime(mimeType: String): String {
        val lower = mimeType.lowercase()
        return when {
            "webm" in lower || "opus" in lower -> "webm"
            "mp4" in lower || "m4a" in lower || "aac" in lower -> "mp4"
            else -> "mp4"
        }
    }

    private class OkHttpDownloader : Downloader() {
        override fun execute(request: Request): Response {
            if (NEXT_ENDPOINT in request.url()) {
                return Response(200, "OK", emptyMap(), EMPTY_NEXT_RESPONSE, request.url())
            }
            val builder = okhttp3.Request.Builder()
                .method(request.httpMethod(), request.dataToSend()?.toRequestBody())
                .url(request.url())

            var hasUserAgent = false
            request.headers().forEach { (name, values) ->
                if (name.equals("User-Agent", ignoreCase = true) && values.isNotEmpty()) {
                    hasUserAgent = true
                }
                when {
                    values.size > 1 -> {
                        builder.removeHeader(name)
                        values.forEach { builder.addHeader(name, it) }
                    }
                    values.size == 1 -> builder.header(name, values[0])
                }
            }
            if (!hasUserAgent) {
                builder.header("User-Agent", DEFAULT_UA)
            }

            Http.client.newCall(builder.build()).execute().use { response ->
                val body = response.body?.string().orEmpty()
                val headers = mutableMapOf<String, List<String>>()
                for (i in 0 until response.headers.size) {
                    val name = response.headers.name(i)
                    val value = response.headers.value(i)
                    headers.getOrPut(name) { mutableListOf() }.let { (it as MutableList).add(value) }
                }
                return Response(
                    response.code,
                    response.message,
                    headers,
                    body,
                    response.request.url.toString(),
                )
            }
        }
    }

    private const val DEFAULT_UA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
            "(KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"
}
