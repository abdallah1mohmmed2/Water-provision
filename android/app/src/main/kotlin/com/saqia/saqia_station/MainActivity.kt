package com.saqia.saqia_station

import android.app.Activity
import android.media.MediaPlayer
import android.media.MediaMetadataRetriever
import java.io.File
import java.io.FileOutputStream
import java.util.zip.ZipInputStream
import android.content.ActivityNotFoundException
import android.content.Intent
import android.provider.ContactsContract
import androidx.activity.result.contract.ActivityResultContracts
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterFragmentActivity() {
    private var irrigationTimeTts: android.speech.tts.TextToSpeech? = null
    private var pendingTimeVoiceResult: MethodChannel.Result? = null
    private var timeVoiceSequence = 0
    private var irrigationTimeTtsToken = 0
    // Single native MediaPlayer shared by both audio domains; arbitration queues
    // prevent simultaneous ownership and enforce irrigation-time priority.
    private var unifiedAudioPlayer: MediaPlayer? = null
    private var unifiedAudioPlayerOwner: String? = null
    private var irrigationAudioPlayer: MediaPlayer?
        get() = unifiedAudioPlayer
        set(value) { unifiedAudioPlayer = value }
    private var erpAlertAudioPlayer: MediaPlayer?
        get() = unifiedAudioPlayer
        set(value) { unifiedAudioPlayer = value }
    private val irrigationAudioQueue = mutableListOf<File>()
    private val irrigationAudioHandler = Handler(Looper.getMainLooper())
    private var irrigationAudioTrimRunnable: Runnable? = null
    // Invalidates asynchronous MediaPlayer callbacks after stop/interruption/fallback.
    private var irrigationAudioGeneration = 0

    private data class ErpAlertAudioItem(val clip: String, val speed: Float = 1.0f)
    private val erpAlertAudioQueue = mutableListOf<ErpAlertAudioItem>()
    // A MethodChannel result is completed only after the entire queued alert has
    // finished (including the event gap), so one-time welcome markers are not
    // persisted merely because an alert was accepted into the queue.
    private val erpAlertAudioCompletionQueue = mutableListOf<MethodChannel.Result>()
    private val erpAlertAudioHandler = Handler(Looper.getMainLooper())
    private var erpAlertAudioRunnable: Runnable? = null
    private var erpAlertAudioTts: android.speech.tts.TextToSpeech? = null
    private var erpAlertAudioTtsReady = false
    private var erpAlertAudioTtsPending: (() -> Unit)? = null
    private var erpAlertAudioTtsCurrentClip: ErpAlertAudioItem? = null
    private var erpAlertAudioToken = 0
    private var erpAlertAudioTtsSpeaking = false
    private data class IrrigationTimeAnnouncement(
        val clips: List<String>? = null,
        val text: String? = null,
        val result: MethodChannel.Result? = null,
    )
    private val irrigationTimeAnnouncements = mutableListOf<IrrigationTimeAnnouncement>()
    private var activeIrrigationAnnouncement: IrrigationTimeAnnouncement? = null

    // Measured audible-end positions (ms) in the original MP3s, after their long trailing silence.
    // Keep originals unchanged; trim silence at runtime to avoid awkward gaps between words.
    private val audibleEndMs = mapOf(
        "am" to 911, "and" to 674, "from" to 730, "to" to 646, "pm" to 996,
        "h_1" to 1273, "h_2" to 1221, "h_3" to 1268, "h_4" to 1206,
        "h_5" to 1299, "h_6" to 1322, "h_7" to 1225, "h_8" to 1225,
        "h_9" to 1250, "h_10" to 1258, "h_11" to 1711, "h_12" to 1683,
        "n_1" to 1258, "n_2" to 994, "n_3" to 1058, "n_4" to 935,
        "n_5" to 942, "n_6" to 949, "n_7" to 950, "n_8" to 1075,
        "n_9" to 917, "n_10" to 986, "n_11" to 1300, "n_12" to 1511,
        "n_13" to 1454, "n_14" to 1434, "n_15" to 571, "n_16" to 1378,
        "n_17" to 1381, "n_18" to 1523, "n_19" to 1381, "n_20" to 1162,
        "n_21" to 1731, "n_22" to 1635, "n_23" to 1670, "n_24" to 1572,
        "n_25" to 1608, "n_26" to 1607, "n_27" to 1591, "n_28" to 1679,
        "n_29" to 1578, "n_30" to 711, "n_31" to 1799, "n_32" to 1694,
        "n_33" to 1735, "n_34" to 1656, "n_35" to 1663, "n_36" to 1642,
        "n_37" to 1688, "n_38" to 1736, "n_39" to 1643, "n_40" to 1159,
        "n_41" to 1755, "n_42" to 1685, "n_43" to 1709, "n_44" to 1612,
        "n_45" to 1659, "n_46" to 1627, "n_47" to 1628, "n_48" to 1705,
        "n_49" to 1621, "n_50" to 1151, "n_51" to 1727, "n_52" to 1663,
        "n_53" to 1656, "n_54" to 1575, "n_55" to 1615, "n_56" to 1619,
        "n_57" to 1634, "n_58" to 1674, "n_59" to 1572
    )

    // A non-empty file can still be a truncated or undecodable MP3. Validate its
    // container metadata as part of cache health so corrupted local copies are rebuilt.
    private fun isPlayableAudioFile(file: File): Boolean {
        if (!file.isFile || file.length() <= 0L) return false
        val retriever = MediaMetadataRetriever()
        return try {
            retriever.setDataSource(file.absolutePath)
            val duration = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull() ?: 0L
            duration > 0L
        } catch (_: Exception) {
            false
        } finally {
            try { retriever.release() } catch (_: Exception) { }
        }
    }

    private fun cachedUnifiedAudio(): File {
        val cache = File(cacheDir, "saqia_unified_audio_v1")
        val manifest = org.json.JSONObject(
            assets.open("flutter_assets/assets/audio/saqia_audio_manifest.json")
                .bufferedReader().use { it.readText() }
        )
        val expectedBundleSha = manifest.getString("bundleSha256")
        val expectedCount = manifest.getInt("expectedMp3Count")
        val requiredNames = buildSet {
            addAll(listOf("from.mp3", "to.mp3", "and.mp3", "am.mp3", "pm.mp3"))
            for (hour in 1..12) add("h_$hour.mp3")
            for (minute in 1..59) add("n_$minute.mp3")
            for (number in 1..99) add("num_$number.mp3")
            for (hundred in 1..9) add("hundred_$hundred.mp3")
            addAll(listOf("thousand_1.mp3", "thousand_2.mp3", "thousand_unit.mp3"))
            addAll(listOf("riyal.mp3", "liter.mp3", "hour_unit.mp3", "minute_unit.mp3"))
            addAll(listOf(
                "conflict_owner.mp3", "diesel_rem_prefix.mp3", "end_before_start.mp3",
                "expense_prefix.mp3", "oil_change_alert.mp3", "partner_share_required.mp3",
                "receipt_prefix.mp3", "total_duration_prefix.mp3", "welcome_promo.mp3",
                "worker_salary_required.mp3"
            ))
        }
        val marker = File(cache, ".bundle_sha256")
        fun cacheIsValid(): Boolean {
            val files = cache.listFiles()?.filter { it.extension.equals("mp3", true) } ?: return false
            return marker.isFile && marker.readText().trim() == expectedBundleSha &&
                files.map { it.name }.toSet() == requiredNames &&
                files.size == expectedCount && files.all { it.length() > 0L }
        }
        if (cacheIsValid()) return cache

        cache.deleteRecursively()
        cache.mkdirs()
        val bundlePath = "flutter_assets/assets/audio/irrigation_time/saqia_audio_bundle.zip"
        val bundleBytes = assets.open(bundlePath).use { it.readBytes() }
        val actualBundleSha = java.security.MessageDigest.getInstance("SHA-256")
            .digest(bundleBytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        if (actualBundleSha != expectedBundleSha) {
            cache.deleteRecursively()
            throw IllegalStateException("Unified audio bundle checksum mismatch")
        }
        ZipInputStream(bundleBytes.inputStream()).use { zip ->
            var entry = zip.nextEntry
            while (entry != null) {
                if (!entry.isDirectory && entry.name.endsWith(".mp3", true) &&
                    !entry.name.contains("..") && entry.name.startsWith("saqia_audio_bundle/")) {
                    val name = File(entry.name).name
                    if (name in requiredNames) {
                        FileOutputStream(File(cache, name)).use { output -> zip.copyTo(output) }
                    }
                }
                zip.closeEntry()
                entry = zip.nextEntry
            }
        }
        val extracted = cache.listFiles()?.filter { it.extension.equals("mp3", true) } ?: emptyList()
        if (extracted.size != expectedCount || extracted.map { it.name }.toSet() != requiredNames ||
            extracted.any { !isPlayableAudioFile(it) }) {
            cache.deleteRecursively()
            throw IllegalStateException("Unified audio bundle extraction/validation failed")
        }
        marker.writeText(expectedBundleSha)
        return cache
    }

    private fun invalidateUnifiedAudioCache() {
        File(cacheDir, "saqia_unified_audio_v1").deleteRecursively()
    }

    private fun stopIrrigationAudio() {
        // Increment before releasing: callbacks from prepare/seek/completion/error may still arrive.
        irrigationAudioGeneration++
        irrigationAudioTrimRunnable?.let { irrigationAudioHandler.removeCallbacks(it) }
        irrigationAudioTrimRunnable = null
        irrigationAudioQueue.clear()
        if (unifiedAudioPlayerOwner == "time") {
            irrigationAudioPlayer?.let { player ->
                irrigationAudioPlayer = null
                try { player.stop() } catch (_: Exception) { }
                try { player.release() } catch (_: Exception) { }
            }
            unifiedAudioPlayerOwner = null
        }
    }

    private fun playIrrigationClips(clips: List<String>, result: MethodChannel.Result?) {
        val safeClip = Regex("^(from|to|and|am|pm|h_(1[0-2]|[1-9])|n_([1-9]|[1-5][0-9]))$")
        if (clips.isEmpty() || clips.any { !safeClip.matches(it) }) {
            result?.success(false)
            return
        }
        // FIFO avoids the old behavior where a second time selection cut off the first.
        irrigationTimeAnnouncements.add(IrrigationTimeAnnouncement(clips = clips.toList(), result = result))
        pumpIrrigationTimeAnnouncements()
    }

    private fun isErpAlertPlaybackActive(): Boolean =
        erpAlertAudioPlayer != null || erpAlertAudioQueue.isNotEmpty() ||
            erpAlertAudioTtsSpeaking || erpAlertAudioRunnable != null

    private fun pumpIrrigationTimeAnnouncements() {
        if (activeIrrigationAnnouncement != null || erpAlertAudioPlayer != null) return
        if (irrigationTimeAnnouncements.isNotEmpty()) {
            // Time voice has priority: cancel ERP TTS and inter-clip pause, but let
            // an already-playing ERP MP3 finish naturally before taking the shared lane.
            if (erpAlertAudioTtsSpeaking) {
                // A number TTS segment is dequeued before speaking; put it back so
                // irrigation priority does not silently drop part of the ERP event.
                erpAlertAudioTtsCurrentClip?.let { erpAlertAudioQueue.add(0, it) }
                erpAlertAudioTtsCurrentClip = null
                erpAlertAudioToken++
                erpAlertAudioTts?.stop()
                erpAlertAudioTtsSpeaking = false
                erpAlertAudioTtsPending = null
            }
            erpAlertAudioRunnable?.let { erpAlertAudioHandler.removeCallbacks(it) }
            erpAlertAudioRunnable = null
        }
        if (irrigationTimeAnnouncements.isEmpty()) {
            // Irrigation announcements have strict priority; ERP starts only after this queue drains.
            pumpErpAlertsWhenIrrigationIdle()
            return
        }
        val announcement = irrigationTimeAnnouncements.removeAt(0)
        activeIrrigationAnnouncement = announcement
        val clips = announcement.clips
        if (clips != null) {
            try {
                val cache = cachedUnifiedAudio()
                stopIrrigationAudio()
                irrigationAudioQueue.addAll(clips.map { File(cache, it + ".mp3") })
                playNextIrrigationClip()
            } catch (_: Exception) {
                stopIrrigationAudio()
                fallbackActiveTimeAnnouncement()
            }
        } else {
            speakQueuedIrrigationTime(announcement.text ?: "")
        }
    }

    private fun finishIrrigationTimeAnnouncement(success: Boolean = true) {
        val completed = activeIrrigationAnnouncement
        activeIrrigationAnnouncement = null
        completed?.result?.success(success)
        pumpIrrigationTimeAnnouncements()
    }

    private fun fallbackTextForTimeClips(clips: List<String>): String =
        clips.mapNotNull { clip ->
            when {
                clip == "from" -> "من"
                clip == "to" -> "إلى"
                clip == "and" -> "و"
                clip.startsWith("h_") -> "الساعة " + clip.substringAfter("h_")
                clip.startsWith("n_") -> clip.substringAfter("n_") + " دقيقة"
                clip == "am" -> "صباحاً"
                clip == "pm" -> "مساءً"
                else -> null
            }
        }.joinToString(" ")

    private fun fallbackActiveTimeAnnouncement() {
        val active = activeIrrigationAnnouncement ?: return
        val clips = active.clips
        if (clips == null) {
            finishIrrigationTimeAnnouncement()
            return
        }
        activeIrrigationAnnouncement = IrrigationTimeAnnouncement(
            text = fallbackTextForTimeClips(clips),
            result = active.result,
        )
        speakQueuedIrrigationTime(activeIrrigationAnnouncement?.text ?: "")
    }

    // ERP never interrupts irrigation-time playback. The irrigation queue owns the audio lane.
    private fun isIrrigationTimeBusy(): Boolean =
        activeIrrigationAnnouncement != null || irrigationTimeAnnouncements.isNotEmpty() ||
            irrigationAudioPlayer != null || irrigationAudioQueue.isNotEmpty()

    private fun pumpErpAlertsWhenIrrigationIdle() {
        if (isIrrigationTimeBusy()) return
        if (erpAlertAudioPlayer == null && !erpAlertAudioTtsSpeaking &&
            erpAlertAudioRunnable == null && erpAlertAudioQueue.isNotEmpty()) {
            playNextErpAlertClip()
        }
    }

    private fun playNextIrrigationClip() {
        if (irrigationAudioQueue.isEmpty()) {
            finishIrrigationTimeAnnouncement()
            return
        }
        val generation = irrigationAudioGeneration
        val file = irrigationAudioQueue.removeAt(0)
        val player = MediaPlayer()
        irrigationAudioPlayer = player
        unifiedAudioPlayerOwner = "time"
        fun isCurrent(candidate: MediaPlayer): Boolean =
            generation == irrigationAudioGeneration && irrigationAudioPlayer === candidate
        fun releaseIfStale(candidate: MediaPlayer) {
            if (!isCurrent(candidate)) {
                try { candidate.release() } catch (_: Exception) { }
            }
        }
        val clipId = file.nameWithoutExtension
        val startTrimMs = when (clipId) {
            "am" -> 175
            "and" -> 245
            "from" -> 240
            "pm" -> 205
            "to" -> 255
            else -> 70
        }
        try {
            player.setDataSource(file.absolutePath)
            player.setOnPreparedListener { prepared ->
                if (!isCurrent(prepared)) {
                    releaseIfStale(prepared)
                    return@setOnPreparedListener
                }
                try {
                    val speed = if (clipId == "from" || clipId == "to" || clipId == "and") 0.92f else 1.0f
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                        prepared.playbackParams = prepared.playbackParams.setSpeed(speed)
                    }
                    var playbackStarted = false
                    // Seeking is optional: some Android/device decoders never deliver seek-complete
                    // reliably for these bundled MP3s. Keep a watchdog so the announcement cannot
                    // silently stall; if seek fails to callback, start from the beginning.
                    val seekWatchdog = Runnable {
                        if (isCurrent(player) && !playbackStarted) {
                            try {
                                playbackStarted = true
                                prepared.start()
                            } catch (_: Exception) {
                                if (isCurrent(player)) {
                                    stopIrrigationAudio()
                                    fallbackActiveTimeAnnouncement()
                                }
                            }
                        }
                    }
                    prepared.setOnSeekCompleteListener { seeked ->
                        if (!isCurrent(seeked)) {
                            releaseIfStale(seeked)
                            return@setOnSeekCompleteListener
                        }
                        if (playbackStarted) return@setOnSeekCompleteListener
                        irrigationAudioHandler.removeCallbacks(seekWatchdog)
                        try {
                            playbackStarted = true
                            seeked.start()
                            val audibleEnd = audibleEndMs[clipId] ?: (seeked.duration - 120)
                            val margin = if (clipId == "from" || clipId == "to" || clipId == "and") 20 else 35
                            val connectorPause = if (clipId == "and") 140L else 0L
                            val playbackMs = (((audibleEnd - startTrimMs - margin).coerceAtLeast(180)) / speed).toLong() + connectorPause
                            val trim = Runnable {
                                if (isCurrent(player)) {
                                    try { player.stop() } catch (_: Exception) { }
                                    try { player.release() } catch (_: Exception) { }
                                    irrigationAudioPlayer = null
                                    unifiedAudioPlayerOwner = null
                                    irrigationAudioTrimRunnable = null
                                    playNextIrrigationClip()
                                }
                            }
                            irrigationAudioTrimRunnable = trim
                            irrigationAudioHandler.postDelayed(trim, playbackMs)
                        } catch (_: Exception) {
                            if (isCurrent(player)) {
                                stopIrrigationAudio()
                                fallbackActiveTimeAnnouncement()
                            } else releaseIfStale(player)
                        }
                    }
                    irrigationAudioHandler.postDelayed(seekWatchdog, 450)
                    try {
                        prepared.seekTo(startTrimMs)
                    } catch (_: Exception) {
                        // Seek itself is unreliable on some decoders: start untrimmed.
                        irrigationAudioHandler.removeCallbacks(seekWatchdog)
                        if (isCurrent(player) && !playbackStarted) {
                            try {
                                playbackStarted = true
                                prepared.start()
                            } catch (_: Exception) {
                                stopIrrigationAudio()
                                fallbackActiveTimeAnnouncement()
                            }
                        }
                    }
                } catch (_: Exception) {
                    if (isCurrent(player)) {
                        stopIrrigationAudio()
                        fallbackActiveTimeAnnouncement()
                    } else releaseIfStale(player)
                }
            }
            player.setOnCompletionListener { completed ->
                if (!isCurrent(completed)) {
                    releaseIfStale(completed)
                    return@setOnCompletionListener
                }
                irrigationAudioTrimRunnable?.let { runnable -> irrigationAudioHandler.removeCallbacks(runnable) }
                irrigationAudioTrimRunnable = null
                irrigationAudioPlayer = null
                unifiedAudioPlayerOwner = null
                try { completed.release() } catch (_: Exception) { }
                playNextIrrigationClip()
            }
            player.setOnErrorListener { failed, _, _ ->
                if (!isCurrent(failed)) {
                    releaseIfStale(failed)
                    return@setOnErrorListener true
                }
                irrigationAudioTrimRunnable?.let { runnable -> irrigationAudioHandler.removeCallbacks(runnable) }
                irrigationAudioTrimRunnable = null
                irrigationAudioPlayer = null
                unifiedAudioPlayerOwner = null
                try { failed.release() } catch (_: Exception) { }
                invalidateUnifiedAudioCache()
                stopIrrigationAudio()
                fallbackActiveTimeAnnouncement()
                true
            }
            player.prepareAsync()
        } catch (_: Exception) {
            if (isCurrent(player)) {
                irrigationAudioPlayer = null
                unifiedAudioPlayerOwner = null
                try { player.release() } catch (_: Exception) { }
                stopIrrigationAudio()
                fallbackActiveTimeAnnouncement()
            } else releaseIfStale(player)
        }
    }

    private fun stopErpAlertAudio() {
        erpAlertAudioToken++
        erpAlertAudioRunnable?.let { erpAlertAudioHandler.removeCallbacks(it) }
        erpAlertAudioRunnable = null
        erpAlertAudioQueue.clear()
        erpAlertAudioCompletionQueue.forEach { it.success(false) }
        erpAlertAudioCompletionQueue.clear()
        if (unifiedAudioPlayerOwner == "erp") {
            erpAlertAudioPlayer?.let { player ->
                try { player.stop() } catch (_: Exception) { }
                player.release()
            }
            erpAlertAudioPlayer = null
            unifiedAudioPlayerOwner = null
        }
        erpAlertAudioTtsPending = null
        erpAlertAudioTtsCurrentClip = null
        erpAlertAudioTtsSpeaking = false
        erpAlertAudioTts?.stop()
        pumpIrrigationTimeAnnouncements()
    }

    private fun playErpAlertClips(clips: List<String>, result: MethodChannel.Result) {
        val clipPattern = Regex("^[a-z][a-z0-9_]*$")
        val ttsPattern = Regex("^tts:[0-9]+(?:\\.[0-9]+)?$")
        if (clips.isEmpty() || clips.any { !clipPattern.matches(it) && !ttsPattern.matches(it) }) {
            result.success(false)
            return
        }
        try {
            val cache = cachedUnifiedAudio()
            for (clip in clips) {
                if (!clip.startsWith("tts:") && !File(cache, "$clip.mp3").exists()) {
                    result.success(false)
                    return
                }
            }

            // ERP events remain FIFO, but are held until every queued irrigation-time
            // announcement has completed. They must not stop or restart irrigation audio.
            val eventSpeed = if (clips.firstOrNull() in setOf("receipt_prefix", "expense_prefix", "total_duration_prefix")) 1.35f else 1.0f
            erpAlertAudioQueue.addAll(clips.map { ErpAlertAudioItem(it, eventSpeed) })
            erpAlertAudioQueue.add(ErpAlertAudioItem("__event_pause__"))
            erpAlertAudioCompletionQueue.add(result)
            pumpErpAlertsWhenIrrigationIdle()
        } catch (_: Exception) {
            stopErpAlertAudio()
            result.success(false)
        }
    }

    private fun playNextErpAlertClip() {
        // Yield between ERP clips when a time announcement is waiting; resume the FIFO
        // ERP queue only after the irrigation-time queue has drained.
        if (irrigationTimeAnnouncements.isNotEmpty() && erpAlertAudioPlayer == null &&
            !erpAlertAudioTtsSpeaking && erpAlertAudioRunnable == null) {
            pumpIrrigationTimeAnnouncements()
            return
        }
        if (erpAlertAudioQueue.isEmpty()) {
            pumpIrrigationTimeAnnouncements()
            return
        }
        if (isIrrigationTimeBusy()) {
            pumpIrrigationTimeAnnouncements()
            return
        }
        val token = erpAlertAudioToken
        val item = erpAlertAudioQueue.removeAt(0)
        val clip = item.clip
        if (clip == "__event_pause__") {
            val pause = Runnable {
                if (token == erpAlertAudioToken) {
                    erpAlertAudioRunnable = null
                    if (erpAlertAudioCompletionQueue.isNotEmpty()) {
                        erpAlertAudioCompletionQueue.removeAt(0).success(true)
                    }
                    playNextErpAlertClip()
                }
            }
            erpAlertAudioRunnable = pause
            erpAlertAudioHandler.postDelayed(pause, 350)
            return
        }
        if (clip.startsWith("tts:")) {
            speakErpAlertNumber(clip.substringAfter("tts:"), token, item.speed) {
                if (token == erpAlertAudioToken) playNextErpAlertClip()
            }
            return
        }
        val cache = try { cachedUnifiedAudio() } catch (_: Exception) {
            stopErpAlertAudio()
            return
        }
        val file = File(cache, "$clip.mp3")
        if (!file.exists()) {
            playNextErpAlertClip()
            return
        }
        val player = MediaPlayer()
        erpAlertAudioPlayer = player
        unifiedAudioPlayerOwner = "erp"
        try {
            player.setDataSource(file.absolutePath)
            player.setOnPreparedListener { prepared ->
                if (token != erpAlertAudioToken) {
                    prepared.release()
                    return@setOnPreparedListener
                }
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && item.speed != 1.0f) {
                        prepared.playbackParams = prepared.playbackParams.setSpeed(item.speed)
                    }
                    prepared.start()
                } catch (_: Exception) {
                    prepared.release()
                    if (erpAlertAudioPlayer === prepared) {
                        erpAlertAudioPlayer = null
                        unifiedAudioPlayerOwner = null
                    }
                    playNextErpAlertClip()
                }
            }
            player.setOnCompletionListener { completed ->
                completed.release()
                if (erpAlertAudioPlayer === completed) {
                    erpAlertAudioPlayer = null
                    unifiedAudioPlayerOwner = null
                }
                val pause = Runnable {
                    if (token == erpAlertAudioToken) {
                        erpAlertAudioRunnable = null
                        playNextErpAlertClip()
                    }
                }
                erpAlertAudioRunnable = pause
                erpAlertAudioHandler.postDelayed(pause, 70)
            }
            player.setOnErrorListener { failed, _, _ ->
                failed.release()
                if (erpAlertAudioPlayer === failed) {
                    erpAlertAudioPlayer = null
                    unifiedAudioPlayerOwner = null
                }
                invalidateUnifiedAudioCache()
                if (token == erpAlertAudioToken) playNextErpAlertClip()
                true
            }
            player.prepareAsync()
        } catch (_: Exception) {
            player.release()
            if (erpAlertAudioPlayer === player) {
                erpAlertAudioPlayer = null
                unifiedAudioPlayerOwner = null
            }
            if (token == erpAlertAudioToken) playNextErpAlertClip()
        }
    }

    private fun speakErpAlertNumber(text: String, token: Int, speed: Float, onDone: () -> Unit) {
        erpAlertAudioTtsPending = onDone
        erpAlertAudioTtsCurrentClip = ErpAlertAudioItem("tts:$text", speed)
        erpAlertAudioTtsSpeaking = true
        if (erpAlertAudioTts == null) {
            erpAlertAudioTts = android.speech.tts.TextToSpeech(this) { status ->
                val engine = erpAlertAudioTts
                if (engine == null || status != android.speech.tts.TextToSpeech.SUCCESS) {
                    erpAlertAudioTtsReady = false
                    if (token != erpAlertAudioToken) return@TextToSpeech
                    erpAlertAudioTtsSpeaking = false
                    erpAlertAudioTtsCurrentClip = null
                    val callback = erpAlertAudioTtsPending
                    erpAlertAudioTtsPending = null
                    callback?.invoke()
                    return@TextToSpeech
                }
                val languageStatus = engine.setLanguage(java.util.Locale("ar"))
                erpAlertAudioTtsReady = languageStatus != android.speech.tts.TextToSpeech.LANG_MISSING_DATA &&
                    languageStatus != android.speech.tts.TextToSpeech.LANG_NOT_SUPPORTED
                // Initialization may finish after time voice has taken priority. Record
                // readiness for the queued ERP resume, but never start the stale segment.
                if (token != erpAlertAudioToken) return@TextToSpeech
                installErpAlertTtsListener(token)
                if (erpAlertAudioTtsReady) speakErpAlertTts(text, token, speed)
                else {
                    erpAlertAudioTtsSpeaking = false
                    erpAlertAudioTtsCurrentClip = null
                    val callback = erpAlertAudioTtsPending
                    erpAlertAudioTtsPending = null
                    callback?.invoke()
                }
            }
        } else if (erpAlertAudioTtsReady) {
            installErpAlertTtsListener(token)
            speakErpAlertTts(text, token, speed)
        } else {
            erpAlertAudioTtsSpeaking = false
            erpAlertAudioTtsCurrentClip = null
            val callback = erpAlertAudioTtsPending
            erpAlertAudioTtsPending = null
            callback?.invoke()
        }
    }

    private fun installErpAlertTtsListener(token: Int) {
        erpAlertAudioTts?.setOnUtteranceProgressListener(
            object : android.speech.tts.UtteranceProgressListener() {
                private fun complete() {
                    erpAlertAudioHandler.post {
                        if (token != erpAlertAudioToken) return@post
                        erpAlertAudioTtsSpeaking = false
                        erpAlertAudioTtsCurrentClip = null
                        val callback = erpAlertAudioTtsPending
                        erpAlertAudioTtsPending = null
                        callback?.invoke()
                    }
                }
                override fun onStart(utteranceId: String?) = Unit
                override fun onDone(utteranceId: String?) = complete()
                override fun onError(utteranceId: String?) = complete()
                override fun onError(utteranceId: String?, errorCode: Int) = complete()
            }
        )
    }

    private fun speakErpAlertTts(text: String, token: Int, speed: Float = 1.0f) {
        val engine = erpAlertAudioTts ?: return
        engine.setSpeechRate(speed)
        val status = engine.speak(
            text,
            android.speech.tts.TextToSpeech.QUEUE_FLUSH,
            null,
            "erp-alert-$token-${System.currentTimeMillis()}"
        )
        if (status == android.speech.tts.TextToSpeech.ERROR) {
            erpAlertAudioTtsSpeaking = false
            erpAlertAudioTtsCurrentClip = null
            val callback = erpAlertAudioTtsPending
            erpAlertAudioTtsPending = null
            callback?.invoke()
        }
    }

    private fun startPendingIrrigationAnnouncement() {
        pumpIrrigationTimeAnnouncements()
    }

    private fun announceIrrigationTime(text: String, result: MethodChannel.Result?) {
        if (text.isBlank()) {
            result?.success(false)
            return
        }
        irrigationTimeAnnouncements.add(IrrigationTimeAnnouncement(text = text, result = result))
        pumpIrrigationTimeAnnouncements()
    }

    private fun speakQueuedIrrigationTime(text: String) {
        val engine = irrigationTimeTts
        if (engine != null) {
            speakIrrigationText(engine, text)
            return
        }
        var created: android.speech.tts.TextToSpeech? = null
        created = android.speech.tts.TextToSpeech(this) { status ->
            val tts = created
            if (tts == null || status != android.speech.tts.TextToSpeech.SUCCESS) {
                finishIrrigationTimeAnnouncement(success = false)
                return@TextToSpeech
            }
            irrigationTimeTts = tts
            val language = tts.setLanguage(java.util.Locale("ar"))
            if (language == android.speech.tts.TextToSpeech.LANG_MISSING_DATA ||
                language == android.speech.tts.TextToSpeech.LANG_NOT_SUPPORTED) {
                finishIrrigationTimeAnnouncement(success = false)
                return@TextToSpeech
            }
            speakIrrigationText(tts, text)
        }
        irrigationTimeTts = created
    }

    private fun speakIrrigationText(engine: android.speech.tts.TextToSpeech, text: String) {
        val utteranceId = "saqia-time-" + (++timeVoiceSequence)
        val token = ++irrigationTimeTtsToken
        engine.setOnUtteranceProgressListener(
            object : android.speech.tts.UtteranceProgressListener() {
                private fun complete(callbackId: String?, success: Boolean) {
                    if (token != irrigationTimeTtsToken ||
                        (callbackId != null && callbackId != utteranceId)) return
                    irrigationAudioHandler.post {
                        if (token == irrigationTimeTtsToken && activeIrrigationAnnouncement?.text == text) {
                            finishIrrigationTimeAnnouncement(success && callbackId == utteranceId)
                        }
                    }
                }
                override fun onStart(utteranceId: String?) = Unit
                override fun onDone(utteranceId: String?) = complete(utteranceId, true)
                override fun onError(utteranceId: String?) = complete(utteranceId, false)
                override fun onError(utteranceId: String?, errorCode: Int) = complete(utteranceId, false)
            }
        )
        val status = engine.speak(text, android.speech.tts.TextToSpeech.QUEUE_FLUSH, null, utteranceId)
        if (status == android.speech.tts.TextToSpeech.ERROR) finishIrrigationTimeAnnouncement(success = false)
    }

    override fun onDestroy() {
        pendingTimeVoiceResult?.success(false)
        pendingTimeVoiceResult = null
        irrigationTimeAnnouncements.forEach { it.result?.success(false) }
        irrigationTimeAnnouncements.clear()
        activeIrrigationAnnouncement?.result?.success(false)
        activeIrrigationAnnouncement = null
        irrigationTimeTtsToken++
        stopIrrigationAudio()
        stopErpAlertAudio()
        erpAlertAudioTts?.shutdown()
        erpAlertAudioTts = null
        irrigationTimeTts?.stop()
        irrigationTimeTts?.shutdown()
        irrigationTimeTts = null
        super.onDestroy()
    }


    private val channel = "saqia/device_settings"
    private val bubbleChannel = "saqia/floating_bubble"
    private val contactsChannel = "saqia/contacts"
    private var pendingContactResult: MethodChannel.Result? = null
    private val contactPickerLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { selection ->
            val callback = pendingContactResult ?: return@registerForActivityResult
            pendingContactResult = null
            if (selection.resultCode != Activity.RESULT_OK) {
                callback.success(null)
                return@registerForActivityResult
            }
            val contactUri = selection.data?.data
            if (contactUri == null) {
                callback.error("NO_CONTACT", "لم يتم اختيار رقم هاتف", null)
                return@registerForActivityResult
            }
            try {
                // ACTION_PICK grants temporary access to the chosen phone row,
                // without broad READ_CONTACTS permission.
                val projection = arrayOf(ContactsContract.CommonDataKinds.Phone.NUMBER)
                val number = contentResolver.query(contactUri, projection, null, null, null)?.use { cursor ->
                    if (!cursor.moveToFirst()) null
                    else {
                        val index = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.NUMBER)
                        if (index < 0) null else cursor.getString(index)
                    }
                }
                if (number.isNullOrBlank()) {
                    callback.error("NO_PHONE", "جهة الاتصال المختارة لا تحتوي على رقم هاتف", null)
                } else {
                    callback.success(number)
                }
            } catch (exception: SecurityException) {
                callback.error("CONTACT_ACCESS_DENIED", "تعذر قراءة رقم جهة الاتصال المختارة", null)
            } catch (exception: Exception) {
                callback.error("CONTACT_PICK_FAILED", "تعذر جلب رقم الهاتف من جهات الاتصال", null)
            }
        }
    private var pendingQuickAction: String? = null
    private var bubbleMethodChannel: MethodChannel? = null
    private var activityResumed = false

    private fun notifyBubbleVisibility(foreground: Boolean) {
        sendBroadcast(Intent(FloatingBubbleService.ACTION_APP_VISIBILITY).apply {
            setPackage(packageName)
            putExtra(FloatingBubbleService.EXTRA_APP_FOREGROUND, foreground)
        })
    }

    override fun onResume() {
        super.onResume()
        activityResumed = true
        notifyBubbleVisibility(true)
    }

    override fun onPause() {
        activityResumed = false
        notifyBubbleVisibility(false)
        super.onPause()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "saqia/message_composer")
            .setMethodCallHandler { call, result ->
                if (call.method != "composeSms") {
                    result.notImplemented()
                } else {
                    val phone = call.argument<String>("phone")
                    val message = call.argument<String>("message")
                    if (phone == null || !phone.matches(Regex("[0-9]{8,15}")) || message == null) {
                        result.error("INVALID_MESSAGE", "تعذر تجهيز رقم الهاتف ونص الرسالة", null)
                    } else {
                        try {
                            // ACTION_SENDTO opens a composer; the user still presses Send.
                            startActivity(Intent(Intent.ACTION_SENDTO, Uri.fromParts("smsto", phone, null)).apply {
                                putExtra("sms_body", message)
                            })
                            result.success(true)
                        } catch (exception: ActivityNotFoundException) {
                            result.success(false)
                        } catch (exception: SecurityException) {
                            result.success(false)
                        }
                    }
                }
            }
        pendingQuickAction = intent?.getStringExtra(EXTRA_QUICK_ACTION)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, contactsChannel)
            .setMethodCallHandler { call, result ->
                if (call.method != "pickPhoneNumber") {
                    result.notImplemented()
                } else if (pendingContactResult != null) {
                    result.error("PICK_IN_PROGRESS", "يتم اختيار رقم هاتف بالفعل", null)
                } else {
                    pendingContactResult = result
                    try {
                        val pickIntent = Intent(Intent.ACTION_PICK).apply {
                            type = ContactsContract.CommonDataKinds.Phone.CONTENT_TYPE
                        }
                        contactPickerLauncher.launch(pickIntent)
                    } catch (exception: ActivityNotFoundException) {
                        pendingContactResult = null
                        result.error("NO_CONTACTS_APP", "لا يوجد تطبيق جهات اتصال يدعم اختيار الأرقام", null)
                    } catch (exception: Exception) {
                        pendingContactResult = null
                        result.error("CONTACT_PICK_FAILED", "تعذر فتح جهات الاتصال", null)
                    }
                }
            }
        bubbleMethodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, bubbleChannel)
        bubbleMethodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "canDrawOverlays" -> result.success(Build.VERSION.SDK_INT < Build.VERSION_CODES.M || Settings.canDrawOverlays(this))
                "isBubbleRunning" -> result.success(FloatingBubbleService.isRunning)
                "consumePendingQuickAction" -> {
                    val action = pendingQuickAction
                    pendingQuickAction = null
                    result.success(action)
                }
                "requestOverlayPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !Settings.canDrawOverlays(this)) {
                        startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
                    }
                    result.success(true)
                }
                "startBubble" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !Settings.canDrawOverlays(this)) {
                        result.error("OVERLAY_PERMISSION", "يجب السماح بالظهور فوق التطبيقات أولاً", null)
                    } else {
                        val serviceIntent = Intent(this, FloatingBubbleService::class.java).apply {
                            putExtra(FloatingBubbleService.EXTRA_APP_FOREGROUND, activityResumed)
                        }
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) startForegroundService(serviceIntent) else startService(serviceIntent)
                        result.success(true)
                    }
                }
                "stopBubble" -> {
                    stopService(Intent(this, FloatingBubbleService::class.java))
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "saqia/app_shortcut")
            .setMethodCallHandler { call, result ->
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                    result.error("SHORTCUT_UNSUPPORTED", "تتطلب اختصارات الشاشة الرئيسية Android 8 أو أحدث", null)
                    return@setMethodCallHandler
                }
                val preferences = getSharedPreferences("saqia_home_shortcut", MODE_PRIVATE)
                val shortcutId = "saqia_custom_home_shortcut"
                val customIconFile = File(filesDir, "saqia_home_shortcut_icon.png")

                fun submitShortcut(label: String): Boolean {
                    val shortcutManager = getSystemService(android.content.pm.ShortcutManager::class.java)
                        ?: return false
                    if (!shortcutManager.isRequestPinShortcutSupported) return false
                    val launchIntent = Intent(this, MainActivity::class.java).apply {
                        action = Intent.ACTION_MAIN
                        addCategory(Intent.CATEGORY_LAUNCHER)
                        flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
                    }
                    val iconBitmap = if (customIconFile.isFile) {
                        android.graphics.BitmapFactory.decodeFile(customIconFile.absolutePath)
                    } else null
                    val icon = if (iconBitmap != null) {
                        android.graphics.drawable.Icon.createWithBitmap(iconBitmap)
                    } else {
                        android.graphics.drawable.Icon.createWithResource(this, R.mipmap.ic_launcher)
                    }
                    val shortcut = android.content.pm.ShortcutInfo.Builder(this, shortcutId)
                        .setShortLabel(label.take(10))
                        .setLongLabel(label)
                        .setIcon(icon)
                        .setIntent(launchIntent)
                        .build()
                    val accepted = if (shortcutManager.pinnedShortcuts.any { it.id == shortcutId }) {
                        shortcutManager.updateShortcuts(listOf(shortcut))
                    } else {
                        shortcutManager.requestPinShortcut(shortcut, null)
                    }
                    if (accepted) preferences.edit().putString("label", label).apply()
                    return accepted
                }

                when (call.method) {
                    "getShortcutLabel" -> {
                        val defaultLabel = applicationInfo.loadLabel(packageManager).toString()
                        result.success(preferences.getString("label", defaultLabel) ?: defaultLabel)
                    }
                    "getShortcutIcon" -> {
                        result.success(if (customIconFile.isFile) customIconFile.readBytes() else null)
                    }
                    "setShortcutLabel" -> {
                        val label = call.argument<String>("label")?.trim()
                        if (label.isNullOrEmpty() || label.length > 40) {
                            result.error("INVALID_SHORTCUT_LABEL", "اسم الاختصار يجب أن يكون بين حرف واحد و40 حرفًا", null)
                            return@setMethodCallHandler
                        }
                        result.success(submitShortcut(label))
                    }
                    "setShortcutIcon" -> {
                        val bytes = call.argument<ByteArray>("imageBytes")
                        if (bytes == null || bytes.isEmpty() || bytes.size > 8 * 1024 * 1024) {
                            result.error("INVALID_SHORTCUT_ICON", "الصورة غير صالحة أو أكبر من 8 ميجابايت", null)
                            return@setMethodCallHandler
                        }
                        val source = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
                        if (source == null) {
                            result.error("INVALID_SHORTCUT_ICON", "تعذر قراءة الصورة المختارة", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val side = minOf(source.width, source.height)
                            val square = android.graphics.Bitmap.createBitmap(
                                source,
                                (source.width - side) / 2,
                                (source.height - side) / 2,
                                side,
                                side
                            )
                            val normalized = android.graphics.Bitmap.createScaledBitmap(square, 384, 384, true)
                            if (square !== source) square.recycle()
                            if (normalized !== square) normalized.let { /* retained until PNG is written */ }
                            val saved = customIconFile.outputStream().use { output ->
                                normalized.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, output)
                            }
                            if (normalized !== source) normalized.recycle()
                            if (!saved) {
                                result.error("ICON_SAVE_FAILED", "تعذر حفظ صورة الأيقونة", null)
                                return@setMethodCallHandler
                            }
                        } catch (error: Exception) {
                            result.error("ICON_PROCESS_FAILED", error.message ?: "تعذر تجهيز الصورة", null)
                            return@setMethodCallHandler
                        } finally {
                            if (!source.isRecycled) source.recycle()
                        }
                        val defaultLabel = applicationInfo.loadLabel(packageManager).toString()
                        val label = preferences.getString("label", defaultLabel) ?: defaultLabel
                        result.success(submitShortcut(label))
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channel).setMethodCallHandler { call, result ->
            if (call.method == "openNotificationSettings") {
                val settingsIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                        putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                    }
                } else {
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                        data = Uri.parse("package:$packageName")
                    }
                }
                startActivity(settingsIntent)
                result.success(true)
            } else result.notImplemented()
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "saqia/erp_alert_voice")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "playAlertClips" -> playErpAlertClips(call.argument<List<String>>("clips") ?: emptyList(), result)
                    "stopAlertClips" -> {
                        stopErpAlertAudio()
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "saqia/irrigation_time_voice")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "playTimeClips" -> {
                        playIrrigationClips(call.argument<List<String>>("clips") ?: emptyList(), result)
                    }
                    "announceTime" -> {
                        val text = call.argument<String>("text")?.trim()
                        if (text.isNullOrEmpty()) result.error("EMPTY_TIME_TEXT", "لا يوجد وقت للنطق", null)
                        else announceIrrigationTime(text, result)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        intent.getStringExtra(EXTRA_QUICK_ACTION)?.let { action ->
            pendingQuickAction = action
            bubbleMethodChannel?.invokeMethod("quickAction", action, object : MethodChannel.Result {
                override fun success(result: Any?) {
                    if (pendingQuickAction == action) pendingQuickAction = null
                }
                override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) = Unit
                override fun notImplemented() = Unit
            })
        }
    }

    companion object {
        const val EXTRA_QUICK_ACTION = "saqia.quick_action"
    }
}
