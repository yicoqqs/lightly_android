package io.lightlyapp.browser

import android.os.SystemClock
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

internal class QuickTransferSendSession(
    val job: QuickTransferRun,
    private val publish: (finished: Boolean, devices: List<Map<String, Any?>>) -> Unit,
) {
    private val lock = ReentrantLock()
    private val slotsChanged = lock.newCondition()
    private val queue = ArrayDeque<Int>()
    private val devices = linkedMapOf<Int, Map<String, Any?>>()
    private var nextDeviceId = 1
    private var contacts = 0
    private var transferring = 0
    private var idleSince = SystemClock.elapsedRealtime()
    private var finished = false

    fun admit(): Boolean = lock.withLock {
        if (finished || contacts >= 16) return false
        contacts++
        true
    }

    fun disconnect() = lock.withLock {
        contacts--
        if (contacts == 0) idleSince = SystemClock.elapsedRealtime()
    }

    fun expired(): Boolean = lock.withLock {
        contacts == 0 && SystemClock.elapsedRealtime() - idleSince >= TimeUnit.MINUTES.toMillis(5)
    }

    fun hasContactedDevices(): Boolean = lock.withLock { nextDeviceId > 1 }

    fun addDevice(name: String, address: String): Int = lock.withLock {
        checkOpen()
        val id = nextDeviceId++
        devices[id] = mapOf("id" to id, "name" to name, "address" to address, "status" to "choosing_location")
        publish(false, devices.values.toList())
        id
    }

    fun update(id: Int, status: String, progress: Map<String, Any?> = emptyMap()): Unit = lock.withLock {
        if (finished) return
        val device = devices[id] ?: return
        devices[id] = device + progress + ("status" to status)
        publish(false, devices.values.toList())
    }

    fun removeReceiver(id: Int): Unit = lock.withLock {
        if (devices[id]?.get("status") !in setOf("cancelled", "failed")) return
        devices.remove(id)
        publish(finished, devices.values.toList())
    }

    fun finish(interrupted: Boolean = false): Unit = lock.withLock {
        if (finished) return
        finished = true
        devices.replaceAll { _, device ->
            if (device["status"] in setOf("completed", "failed", "cancelled")) device
            else device + ("status" to if (interrupted) "failed" else "cancelled")
        }
        slotsChanged.signalAll()
        publish(true, devices.values.toList())
    }

    fun withSlot(id: Int, sendQueueHeartbeat: (() -> Unit)?, transfer: () -> Unit) {
        lock.withLock {
            checkOpen()
            queue.addLast(id)
        }
        var acquired = false
        var lastHeartbeat = 0L
        val legacyDeadline = SystemClock.elapsedRealtime() + 25_000
        try {
            while (!acquired) {
                lock.withLock {
                    checkOpen()
                    if (canStart(id)) {
                        queue.removeFirst()
                        transferring++
                        acquired = true
                        slotsChanged.signalAll()
                    }
                }
                if (acquired) break
                val now = SystemClock.elapsedRealtime()
                if (sendQueueHeartbeat == null && now >= legacyDeadline) throw IOException("Queue wait expired")
                if (lastHeartbeat == 0L) update(id, "queued")
                if (now - lastHeartbeat >= 4_000 || lastHeartbeat == 0L) {
                    sendQueueHeartbeat?.invoke()
                    lastHeartbeat = now
                }
                lock.withLock {
                    checkOpen()
                    if (!canStart(id)) slotsChanged.await(1, TimeUnit.SECONDS)
                }
            }
            transfer()
        } finally {
            lock.withLock {
                if (acquired) transferring-- else queue.remove(id)
                slotsChanged.signalAll()
            }
        }
    }

    private fun canStart(id: Int): Boolean = transferring < 2 && queue.firstOrNull() == id

    private fun checkOpen() {
        job.checkActive()
        if (finished) throw IOException("Transfer stopped")
    }
}
