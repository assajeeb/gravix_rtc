// Copyright (c) 2026 Gravity Compile. MIT License; see LICENSE.

package com.gravitycompile.gravix_cloud.music

import android.media.AudioRecord
import android.os.SystemClock
import com.gravitycompile.gravix_cloud.GxLog
import org.webrtc.audio.JavaAudioDeviceModule

/**
 * Room music under a mute with the HARDWARE microphone closed (owner decision 2026-11-28,
 * doc/internal/MUSIC_WHILE_MIC_RELEASED.md).
 *
 * webrtc-sdk 150.7871.04's WebRtcAudioRecord$AudioRecordThread reads the (non-volatile) field
 * `useAudioRecord` on every loop:
 *  - false with a recorder open: the thread itself calls releaseAudioResources() (run() 418-477),
 *    i.e. AudioRecord.release(), the OS mic indicator goes off;
 *  - false with no recorder: the buffer is filled from `emptyBytes` (656-684), the
 *    AudioBufferCallback (our [MusicMixerEngine]) runs with bytesRead = 0 (685-758) and the frame
 *    goes to nativeDataIsRecorded (760-787). Nothing blocks in that path: [MusicMixerEngine]
 *    paces it to real time (see its `pace`).
 *  - true with no recorder: the thread re-runs initAudioRecord() + startRecording() itself
 *    (169-415), and on failure sets useAudioRecord = false again (257, 415).
 *
 * The flag is written under `audioRecordStateLock`, which the thread takes every loop (124-147),
 * so the write is seen. The module mute ([MusicMixerEngine.captureMuted] + setMicrophoneMute) is
 * required BEFORE a release and stays on for the whole release: a read() already under way when
 * the flag flips is zeroed by the module (run() 533-571), and the mixer zeroes again.
 */
internal object MusicMicRelease {
  private const val TAG = "GxMicRelease"

  /** The recorder is released by us (the record thread delivers silence + music). */
  @Volatile
  var released = false
    private set

  @Volatile private var releasedAtMs = 0L

  /**
   * Releases the hardware recorder of [adm]'s WebRtcAudioRecord. Refused (false, nothing
   * changed) unless the music mixer is the installed callback of THIS recorder (it is the only
   * clock of the silent path), a music session runs without holdOnMute, and the module mute is on.
   */
  @Synchronized
  fun release(adm: JavaAudioDeviceModule?): Boolean {
    val input = adm?.let { audioInput(it) } ?: return refuse("no audio device module")
    if (!MusicMixerEngine.captureMuted) return refuse("the module mute is off")
    if (MusicMixerEngine.holdOnMute) return refuse("holdOnMute")
    if (!MusicMixerEngine.isActive()) return refuse("no music session")
    val installed = try {
      field(input, "audioBufferCallback").get(input) === MusicMixerEngine
    } catch (t: Throwable) {
      false
    }
    if (!installed) return refuse("the mixer is not this recorder's callback")
    if (!setUseAudioRecord(input, false)) return refuse("useAudioRecord not writable")
    released = true
    releasedAtMs = SystemClock.elapsedRealtime()
    GxLog.i(TAG, "recorder released: the record thread delivers silence + music (open=${recorderOpen(input)})")
    return true
  }

  /**
   * Gives the recorder back. [waitOpen] (unmute): the flag goes back now and this waits up to
   * [timeoutMs] for the record thread to have the new AudioRecord RECORDING; false when it
   * failed (the thread set the flag back to false: no microphone). Otherwise (the track was
   * disabled first, music ended while muted / teardown): waits up to [timeoutMs] for WebRTC to
   * stop the record thread, so the flag never reopens a mic nobody wants, then puts it back;
   * false when the thread was still running at the timeout (the flag is back anyway).
   * Runs off the main thread (it sleeps).
   */
  fun restore(adm: JavaAudioDeviceModule?, waitOpen: Boolean, timeoutMs: Long): Boolean {
    val input = adm?.let { audioInput(it) }
    if (input == null) {
      released = false
      return true
    }
    val t0 = SystemClock.elapsedRealtime()
    val deadline = t0 + timeoutMs
    if (!waitOpen) {
      while (threadAlive(input) && SystemClock.elapsedRealtime() < deadline) SystemClock.sleep(10)
    }
    val stopped = !threadAlive(input)
    setUseAudioRecord(input, true)
    released = false
    val heldMs = if (releasedAtMs > 0) t0 - releasedAtMs else -1
    if (!waitOpen) {
      GxLog.i(TAG, "recorder flag restored after ${SystemClock.elapsedRealtime() - t0} ms (threadStopped=$stopped, released for $heldMs ms)")
      return stopped
    }
    while (SystemClock.elapsedRealtime() < deadline) {
      if (!threadAlive(input)) {
        GxLog.i(TAG, "recorder restored: no record thread (the next start opens the mic)")
        return true
      }
      if (recorderOpen(input)) {
        GxLog.i(TAG, "recorder reopened in ${SystemClock.elapsedRealtime() - t0} ms (released for $heldMs ms)")
        return true
      }
      if (!readUseAudioRecord(input)) {
        GxLog.e(TAG, "recorder reopen FAILED: the record thread gave up on AudioRecord (no microphone)")
        return false
      }
      SystemClock.sleep(5)
    }
    GxLog.e(TAG, "recorder reopen timed out after $timeoutMs ms")
    return false
  }

  /**
   * Safety net (module unmute, fresh capture start, plugin detach): the flag never outlives a
   * release. Also undoes the record thread's OWN fallback (a failed reopen sets
   * useAudioRecord = false, run() 257/415): left alone, every later start would skip the
   * AudioRecord (initRecordingImpl 131) and the mic would stay dead for the process. No wait.
   */
  fun restoreNow(adm: JavaAudioDeviceModule?, why: String, orphanOnly: Boolean = false) {
    // orphanOnly (capture start): an active release is Dart's to give back, in its order
    if (orphanOnly && released) return
    val input = adm?.let { audioInput(it) }
    if (input == null) {
      released = false
      return
    }
    if (!released && readUseAudioRecord(input)) return
    setUseAudioRecord(input, true)
    GxLog.w(TAG, "recorder flag restored by the safety net ($why, wasReleased=$released)")
    released = false
  }

  fun state(adm: JavaAudioDeviceModule?): Map<String, Any?> {
    val input = adm?.let { audioInput(it) }
    return mapOf(
      "released" to released,
      "recorderOpen" to (input?.let { recorderOpen(it) } ?: false),
      "useAudioRecord" to (input?.let { readUseAudioRecord(it) } ?: true),
      "silentFrames" to MusicMixerEngine.silentFrames,
    )
  }

  // ---- reflection (WebRtcAudioRecord is package-private; see MusicMixerPlugin) ----

  private fun refuse(why: String): Boolean {
    GxLog.w(TAG, "recorder release refused: $why")
    return false
  }

  private fun audioInput(adm: JavaAudioDeviceModule): Any? = try {
    adm.javaClass.getField("audioInput").get(adm)
  } catch (_: Throwable) {
    null
  }

  private fun field(input: Any, name: String) =
    input.javaClass.getDeclaredField(name).apply { isAccessible = true }

  private fun setUseAudioRecord(input: Any, on: Boolean): Boolean = try {
    val lock = field(input, "audioRecordStateLock").get(input)!!
    // under the lock the record thread takes every loop: the write is visible to it
    synchronized(lock) { field(input, "useAudioRecord").setBoolean(input, on) }
    true
  } catch (t: Throwable) {
    GxLog.e(TAG, "useAudioRecord=$on failed", t)
    false
  }

  private fun readUseAudioRecord(input: Any): Boolean = try {
    val lock = field(input, "audioRecordStateLock").get(input)!!
    synchronized(lock) { field(input, "useAudioRecord").getBoolean(input) }
  } catch (_: Throwable) {
    true
  }

  private fun recorderOpen(input: Any): Boolean = try {
    val r = field(input, "audioRecord").get(input) as? AudioRecord
    r != null && r.recordingState == AudioRecord.RECORDSTATE_RECORDING
  } catch (_: Throwable) {
    false
  }

  private fun threadAlive(input: Any): Boolean = try {
    field(input, "audioThread").get(input) != null
  } catch (_: Throwable) {
    false
  }
}
