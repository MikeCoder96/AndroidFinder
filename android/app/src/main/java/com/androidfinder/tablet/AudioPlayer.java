package com.androidfinder.tablet;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.os.SystemClock;
import android.util.Log;

/**
 * Plays the Mac's sound (PROTOCOL.md "Sound"): s16le PCM written from the session reader thread
 * without ever blocking it. Plays from the first chunk and never pauses: when starved the track
 * plays silence and resumes when data comes. Once the track is consuming (head moved, or
 * {@link #WARMUP_MS} after play()), latency is caught up without cutting the start of a sound:
 * above {@link #DROP_MS} queued only silent chunks are dropped (the Mac sends silence after every
 * sound); above {@link #STALL_MS} (a link stall) everything is dropped until the queue is back
 * under {@link #RESUME_MS}.
 * Thread-safe: the reader writes, the UI thread may stop it at any time.
 */
final class AudioPlayer {
    private static final String TAG = "AndroidFinder.Audio";
    static final int DROP_MS = 150;
    static final int STALL_MS = 400;
    static final int RESUME_MS = 60;
    /** |sample| at or below this counts as silence. */
    static final int SILENCE = 8;
    /** play() takes ~100–150 ms before the head moves; no dropping before that. */
    static final long WARMUP_MS = 300;
    /** Capacity, not latency: room above STALL_MS so writes fit until the stall drop kicks in. */
    private static final int BUFFER_MS = 600;

    private AudioTrack track;
    private int rate, channels, frameBytes;
    private long framesWritten;
    private boolean playing, consuming, stalled;
    private long playMs;
    private int dropped;
    private long lastDropLogMs;

    /** AUDIO_START: (re)create the track unless it already has this format. */
    synchronized void start(int rate, int channels) {
        if (track != null && rate == this.rate && channels == this.channels) return;
        release();
        int mask = channels == 1 ? AudioFormat.CHANNEL_OUT_MONO : AudioFormat.CHANNEL_OUT_STEREO;
        frameBytes = 2 * channels;
        int min = AudioTrack.getMinBufferSize(rate, mask, AudioFormat.ENCODING_PCM_16BIT);
        int size = Math.max(Math.max(min, 0) * 2, rate * BUFFER_MS / 1000 * frameBytes);
        try {
            track = new AudioTrack.Builder()
                    .setAudioAttributes(new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                            .build())
                    .setAudioFormat(new AudioFormat.Builder()
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setSampleRate(rate)
                            .setChannelMask(mask)
                            .build())
                    .setBufferSizeInBytes(size)
                    .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .build();
        } catch (RuntimeException e) {
            Log.e(TAG, "AudioTrack " + rate + " Hz x" + channels + " failed", e);
            track = null;
            return;
        }
        this.rate = rate;
        this.channels = channels;
        framesWritten = 0;
        playing = false;
        consuming = false;
        stalled = false;
        Log.i(TAG, "start " + rate + " Hz x" + channels + ", buffer " + track.getBufferSizeInFrames()
                + " frames (asked " + size / frameBytes + ", min " + min / frameBytes + ")");
    }

    /** AUDIO: whole frames of interleaved s16le. Never blocks. */
    synchronized void write(byte[] pcm, int len) {
        AudioTrack t = track;
        if (t == null) return;
        int head = t.getPlaybackHeadPosition();
        int queued = (int) framesWritten - head; // wrap-safe: frames since the last flush
        if (playing && !consuming) {
            consuming = head > 0 || SystemClock.uptimeMillis() - playMs >= WARMUP_MS;
        }
        if (consuming) stalled = stalled(stalled, queued, rate);
        if (shouldDrop(stalled, consuming, queued, rate, isSilent(pcm, len))) {
            dropped++;
            long now = SystemClock.uptimeMillis();
            if (now - lastDropLogMs >= 1000) {
                Log.w(TAG, "dropped " + dropped + " chunk(s), " + queued * 1000L / rate + " ms queued");
                dropped = 0;
                lastDropLogMs = now;
            }
            return;
        }
        int n = t.write(pcm, 0, len - len % frameBytes, AudioTrack.WRITE_NON_BLOCKING);
        if (n < 0) {
            Log.w(TAG, "write failed: " + n);
            return;
        }
        framesWritten += n / frameBytes;
        if (!playing) {
            t.play();
            playing = true;
            playMs = SystemClock.uptimeMillis();
        }
    }

    /** AUDIO_STOP, session end, setting off, activity stopped. */
    synchronized void release() {
        AudioTrack t = track;
        if (t == null) return;
        track = null;
        try {
            t.pause();
            t.flush();
            t.stop();
        } catch (IllegalStateException ignored) {
        }
        t.release();
        Log.i(TAG, "stop");
    }

    /** Link-stall catch-up: enter above STALL_MS, leave once under RESUME_MS. */
    static boolean stalled(boolean stalled, int queuedFrames, int rate) {
        long ms = queuedFrames * 1000L / rate;
        return stalled ? ms >= RESUME_MS : ms > STALL_MS;
    }

    /** Drop the incoming chunk? Never before the track consumes; never sound unless stalled. */
    static boolean shouldDrop(boolean stalled, boolean consuming, int queuedFrames, int rate, boolean silent) {
        if (!consuming) return false;
        return stalled || (silent && queuedFrames * 1000L / rate > DROP_MS);
    }

    /** Every s16le sample within ±{@link #SILENCE}. */
    static boolean isSilent(byte[] pcm, int len) {
        for (int i = 0; i + 1 < len; i += 2) {
            int s = (short) ((pcm[i] & 0xFF) | pcm[i + 1] << 8);
            if (s > SILENCE || s < -SILENCE) return false;
        }
        return true;
    }
}
