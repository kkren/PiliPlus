package com.example.piliplus

/** Total payload received in the last second, across concurrent audio/video loaders. */
internal class NetworkSpeedMeter(private val clockMs: () -> Long) {
    private val ticks = LongArray(20) { -1L }
    private val bytes = LongArray(ticks.size)

    @Synchronized
    fun add(count: Int) {
        val tick = clockMs() / 50
        val index = (tick % ticks.size).toInt()
        if (ticks[index] != tick) {
            ticks[index] = tick
            bytes[index] = 0L
        }
        bytes[index] += count
    }

    @Synchronized
    fun bytesPerSecond(): Long {
        val tick = clockMs() / 50
        var total = 0L
        for (i in ticks.indices) {
            if (tick - ticks[i] < ticks.size) total += bytes[i]
        }
        return total
    }
}
