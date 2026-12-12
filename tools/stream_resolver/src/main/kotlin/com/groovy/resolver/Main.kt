package com.groovy.resolver

import com.metrolist.innertubex.InnerTube
import com.metrolist.innertubex.InnerTubeLogLevel
import com.metrolist.innertubex.InnerTubeLogger
import com.metrolist.innertubex.cipher.PlayerConfigRepository
import com.metrolist.innertubex.cipher.RemotePlayerConfigStore
import com.metrolist.innertubex.cipher.YouTubeCipherService
import com.metrolist.innertubex.extraction.AudioQuality
import com.metrolist.innertubex.extraction.ContentHints
import com.metrolist.innertubex.extraction.InnerTubeExtractor
import com.metrolist.innertubex.extraction.PoTokenResult
import com.metrolist.innertubex.extraction.TokenProvider
import com.metrolist.innertubex.extraction.TokenProviderCapabilities
import com.metrolist.innertubex.extraction.YtConfigParserImpl
import com.metrolist.innertubex.extraction.generateClientPlaybackNonce
import com.metrolist.innertubex.models.YouTubeLocale
import com.sun.net.httpserver.HttpServer
import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.plugins.HttpTimeout
import io.ktor.client.plugins.contentnegotiation.ContentNegotiation
import io.ktor.serialization.kotlinx.json.json
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import okhttp3.ConnectionPool
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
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
import java.io.File
import java.net.InetSocketAddress
import java.net.URLDecoder
import java.util.Locale
import java.util.Properties
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

private object Http {
    val client: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectionPool(ConnectionPool(8, 5, TimeUnit.MINUTES))
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .followRedirects(true)
            .build()
    }
}

private object DesktopInnerTubeXResolver {
    private const val PLAYER_CONFIG_URL =
        "https://raw.githubusercontent.com/ZemerTeam/zemer-cipher/master/library/src/main/assets/player_configs.json"
    private const val EXCLUDE_MS = 10 * 60 * 1000L
    private const val KEPT_PLAYERS = 3

    class Extracted(
        val url: String,
        val mimeType: String,
        val profileId: String,
        val headers: Map<String, String>,
    )

    private val baseDir = File(System.getProperty("user.home"), ".groovy/innertubex").apply { mkdirs() }
    private val playerDir = File(baseDir, "players").apply { mkdirs() }
    private val configFile = File(baseDir, "player_config.properties")
    private val props = Properties().apply {
        if (configFile.isFile) configFile.inputStream().use(::load)
    }

    private fun saveProps() {
        runCatching { configFile.outputStream().use { props.store(it, null) } }
    }

    private val repository = object : PlayerConfigRepository {
        override val enabled: Boolean = true
        override val sourceUrl: String = PLAYER_CONFIG_URL
        override val defaultSourceUrl: String = PLAYER_CONFIG_URL
        override var cachedJson: String
            get() = props.getProperty("json", "")
            set(value) { props.setProperty("json", value); saveProps() }
        override var cachedAtMs: Long
            get() = props.getProperty("cached_at_ms", "0").toLongOrNull() ?: 0L
            set(value) { props.setProperty("cached_at_ms", value.toString()); saveProps() }
        override var cachedSourceUrl: String
            get() = props.getProperty("source_url", "")
            set(value) { props.setProperty("source_url", value); saveProps() }
        override var cachedEtag: String
            get() = props.getProperty("etag", "")
            set(value) { props.setProperty("etag", value); saveProps() }
    }

    private val tokenProvider = object : TokenProvider {
        override val capabilities = TokenProviderCapabilities(providers = emptySet(), usesWebView = false)
        override suspend fun getPoToken(videoId: String, visitorData: String, cookie: String?): PoTokenResult? = null
        override suspend fun close() {}
    }

    private val http = HttpClient(OkHttp) {
        engine { preconfigured = Http.client }
        install(ContentNegotiation) {
            json(Json { ignoreUnknownKeys = true; explicitNulls = false; encodeDefaults = true })
        }
        install(HttpTimeout) {
            requestTimeoutMillis = 30_000
            connectTimeoutMillis = 15_000
            socketTimeoutMillis = 20_000
        }
        expectSuccess = false
    }

    private val logger = InnerTubeLogger { event ->
        if (event.level == InnerTubeLogLevel.DEBUG) return@InnerTubeLogger
        System.err.println("[ITX/${event.tag}] ${event.message}")
    }

    private val innerTube = InnerTube(http, logger = logger)
    private val remoteStore = RemotePlayerConfigStore(http, repository, logger)
    private val cipherService = YouTubeCipherService(http, remoteStore, logger)
    private val extractor = InnerTubeExtractor(
        configParser = YtConfigParserImpl(http, innerTube, remoteStore, logger),
        cipherService = cipherService,
        innerTube = innerTube,
        tokenProvider = tokenProvider,
        logger = logger,
    )

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val excluded = ConcurrentHashMap<String, ConcurrentHashMap<String, Long>>()

    fun initAndWarm() {
        scope.launch {
            cipherService.setPreprocessedPlayerCache(::readPlayer, ::writePlayer)
            runCatching {
                val locale = Locale.getDefault()
                innerTube.locale = YouTubeLocale(
                    gl = locale.country.ifBlank { "US" },
                    hl = locale.language.ifBlank { "en" },
                )
                extractor.prewarm()
            }
        }
    }

    private fun readPlayer(key: String): String? =
        File(playerDir, key).takeIf { it.isFile }?.readText()

    private fun writePlayer(key: String, value: String?) {
        val file = File(playerDir, key)
        if (value == null) {
            file.delete()
            return
        }
        val tmp = File(playerDir, "$key.tmp")
        tmp.writeText(value)
        tmp.renameTo(file)
        playerDir.listFiles()?.filter { !it.name.endsWith(".tmp") }?.sortedByDescending { it.lastModified() }
            ?.drop(KEPT_PLAYERS)?.forEach { it.delete() }
    }

    suspend fun extract(videoId: String, skipClients: Set<String> = emptySet()): Extracted? {
        val locale = Locale.getDefault()
        innerTube.locale = YouTubeLocale(
            gl = locale.country.ifBlank { "US" },
            hl = locale.language.ifBlank { "en" },
        )
        val stream = extractor.extract(
            videoId = videoId,
            hints = ContentHints().withStreamCapabilities(allowHls = false, allowSabr = false, allowBoundedRange = true),
            excludedClients = excludedFor(videoId) + skipClients,
            audioQuality = AudioQuality.AUTO,
            clientPlaybackNonce = generateClientPlaybackNonce(),
        ) ?: return null

        val mime = stream.mimeType.orEmpty()
        return Extracted(
            url = stream.audioUrl,
            mimeType = if (stream.codecs.isNullOrBlank()) mime else "$mime; codecs=\"${stream.codecs}\"",
            profileId = stream.profileId,
            headers = stream.headers,
        )
    }

    fun exclude(videoId: String, profileId: String) {
        excluded.getOrPut(videoId) { ConcurrentHashMap() }[profileId] = System.currentTimeMillis() + EXCLUDE_MS
    }

    private fun excludedFor(videoId: String): Set<String> {
        val entries = excluded[videoId] ?: return emptySet()
        val now = System.currentTimeMillis()
        entries.entries.removeAll { it.value <= now }
        return entries.keys.toSet()
    }
}

private object DesktopStreamResolver {
    private const val NEXT_ENDPOINT = "/youtubei/v1/next"
    private const val EMPTY_NEXT_RESPONSE =
        """{"responseContext":{},"contents":{},"currentVideoEndpoint":{},"trackingParams":""}"""
    private const val CACHE_TTL_MS = 4 * 60 * 60 * 1000L
    private const val AUTH_BOUNDARY_BYTES = 1024L * 1024L
    private const val PROBE_READ_BYTES = 16L * 1024L
    private const val DEFAULT_UA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36"

    data class ResolvedStream(
        val url: String,
        val headers: Map<String, String>,
        val ext: String,
        val resolvedAtMs: Long = System.currentTimeMillis(),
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

    private val newPipeLock = Mutex()
    private val inFlight = ConcurrentHashMap<String, Deferred<ResolvedStream>>()
    private val recent = ConcurrentHashMap<String, ResolvedStream>()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val prober by lazy {
        Http.client.newBuilder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.SECONDS)
            .build()
    }

    fun init() {
        DesktopInnerTubeXResolver.initAndWarm()
        runCatching { NewPipe.init(OkHttpDownloader()) }
    }

    suspend fun resolveJson(videoId: String, forceRefresh: Boolean): String {
        if (!forceRefresh) {
            recent[videoId]?.let { cached ->
                if (System.currentTimeMillis() - cached.resolvedAtMs < CACHE_TTL_MS) {
                    return cached.toJsonString()
                }
                recent.remove(videoId, cached)
            }
        } else {
            recent.remove(videoId)
        }
        val stream = coalescedResolve(videoId)
        recent[videoId] = stream
        return stream.toJsonString()
    }

    private suspend fun coalescedResolve(videoId: String): ResolvedStream {
        inFlight[videoId]?.let { return it.await() }
        val walk = scope.async(start = CoroutineStart.LAZY) { resolveUncached(videoId) }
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
        val skip = mutableSetOf<String>()
        repeat(3) {
            val found = try {
                DesktopInnerTubeXResolver.extract(videoId, skip)
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                null
            } ?: return@repeat

            val verdict = withContext(Dispatchers.IO) { probe(found.url, found.headers) }
            if (verdict == Probe.OK) {
                val lower = found.mimeType.lowercase()
                val ext = if ("webm" in lower || "opus" in lower) "webm" else "mp4"
                return ResolvedStream(found.url, found.headers, ext)
            }
            DesktopInnerTubeXResolver.exclude(videoId, found.profileId)
            skip += found.profileId
        }
        return extractWithNewPipe(videoId)
    }

    private suspend fun extractWithNewPipe(videoId: String): ResolvedStream = withContext(Dispatchers.IO) {
        newPipeLock.withLock {
            val extractor = ServiceList.YouTube.getStreamExtractor("https://www.youtube.com/watch?v=$videoId")
            extractor.fetchPage()
            val streams = extractor.audioStreams.filter { it.deliveryMethod == DeliveryMethod.PROGRESSIVE_HTTP }
            val best: AudioStream = streams
                .filter { it.format == MediaFormat.M4A || it.format == MediaFormat.WEBMA || it.format == MediaFormat.OPUS }
                .maxByOrNull { it.averageBitrate }
                ?: streams.maxByOrNull { it.averageBitrate }
                ?: throw IllegalStateException("No progressive audio streams for $videoId")

            val ext = when (best.format) {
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
        val builder = okhttp3.Request.Builder().url(url).header("Range", "bytes=$start-$end")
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
        } catch (_: Exception) {
            Probe.UNREACHABLE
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
            var hasUa = false
            request.headers().forEach { (name, values) ->
                if (name.equals("User-Agent", ignoreCase = true) && values.isNotEmpty()) hasUa = true
                if (values.size == 1) builder.header(name, values[0])
                else if (values.size > 1) {
                    builder.removeHeader(name)
                    values.forEach { builder.addHeader(name, it) }
                }
            }
            if (!hasUa) builder.header("User-Agent", DEFAULT_UA)
            Http.client.newCall(builder.build()).execute().use { response ->
                val body = response.body?.string().orEmpty()
                val headers = mutableMapOf<String, List<String>>()
                for (i in 0 until response.headers.size) {
                    headers.getOrPut(response.headers.name(i)) { mutableListOf() }
                        .let { (it as MutableList).add(response.headers.value(i)) }
                }
                return Response(response.code, response.message, headers, body, response.request.url.toString())
            }
        }
    }
}

private fun parseQuery(rawQuery: String?): Map<String, String> {
    if (rawQuery.isNullOrBlank()) return emptyMap()
    return rawQuery.split("&").mapNotNull { part ->
        val idx = part.indexOf('=')
        if (idx <= 0) null
        else URLDecoder.decode(part.substring(0, idx), "UTF-8") to URLDecoder.decode(part.substring(idx + 1), "UTF-8")
    }.toMap()
}

fun main(args: Array<String>) {
    val port = args.firstOrNull { it.startsWith("--port=") }?.substringAfter("=")?.toIntOrNull() ?: 17890
    DesktopStreamResolver.init()

    val server = HttpServer.create(InetSocketAddress("127.0.0.1", port), 0)
    server.executor = Executors.newCachedThreadPool()

    server.createContext("/health") { exchange ->
        val bytes = "ok".toByteArray()
        exchange.sendResponseHeaders(200, bytes.size.toLong())
        exchange.responseBody.use { it.write(bytes) }
    }

    server.createContext("/resolve") { exchange ->
        val params = parseQuery(exchange.requestURI.rawQuery)
        val videoId = params["videoId"].orEmpty().trim()
        val forceRefresh = params["forceRefresh"] == "1" || params["forceRefresh"] == "true"

        if (videoId.isEmpty()) {
            val err = """{"error":"missing videoId"}""".toByteArray()
            exchange.responseHeaders.set("Content-Type", "application/json")
            exchange.sendResponseHeaders(400, err.size.toLong())
            exchange.responseBody.use { it.write(err) }
            return@createContext
        }

        try {
            val json = runBlocking { DesktopStreamResolver.resolveJson(videoId, forceRefresh) }
            val bytes = json.toByteArray()
            exchange.responseHeaders.set("Content-Type", "application/json")
            exchange.sendResponseHeaders(200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        } catch (e: Exception) {
            val err = JSONObject().put("error", e.message ?: "resolve failed").toString().toByteArray()
            exchange.responseHeaders.set("Content-Type", "application/json")
            exchange.sendResponseHeaders(500, err.size.toLong())
            exchange.responseBody.use { it.write(err) }
        }
    }

    server.start()
    println("Groovy StreamResolver listening on http://127.0.0.1:$port")
}
