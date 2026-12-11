package io.rezivure.libre_location

import android.content.Context
import android.content.ContextWrapper
import android.content.Intent
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
class LibreLocationPluginStopTest {
    private class RecordingContext(base: Context) : ContextWrapper(base) {
        val stoppedServices = mutableListOf<Intent>()

        override fun stopService(service: Intent): Boolean {
            assertFalse("Disable boot recovery before stopping the service",
                TrackingConfig.isTrackingEnabled(this))
            stoppedServices.add(service)
            return true
        }
    }

    private class RecordingResult : MethodChannel.Result {
        var successes = 0
        override fun success(result: Any?) { successes++ }
        override fun error(code: String, message: String?, details: Any?) {
            fail("Unexpected error: $code")
        }
        override fun notImplemented() { fail("stopTracking is implemented") }
    }

    private fun plugin(context: Context, wrapper: LocationManagerWrapper?): LibreLocationPlugin {
        val plugin = LibreLocationPlugin()
        for ((name, value) in mapOf("context" to context, "locationManagerWrapper" to wrapper)) {
            LibreLocationPlugin::class.java.getDeclaredField(name).apply {
                isAccessible = true
                set(plugin, value)
            }
        }
        return plugin
    }

    @Test
    fun `cold engine stops an earlier service even when its wrapper is inactive`() {
        val context = RecordingContext(RuntimeEnvironment.getApplication())
        val wrapper = LocationManagerWrapper(context, onPosition = {})
        assertFalse(wrapper.isTracking)
        TrackingConfig.setTrackingEnabled(context, true)
        val plugin = plugin(context, wrapper)
        val result = RecordingResult()

        plugin.onMethodCall(MethodCall("stopTracking", null), result)

        assertEquals(1, result.successes)
        assertFalse(TrackingConfig.isTrackingEnabled(context))
        assertEquals(LocationService::class.java.name,
            context.stoppedServices.single().component?.className)
    }

    @Test
    fun `repeated stop still disables tracking without a local wrapper`() {
        val context = RecordingContext(RuntimeEnvironment.getApplication())
        TrackingConfig.setTrackingEnabled(context, true)
        val plugin = plugin(context, null)
        val result = RecordingResult()

        repeat(2) { plugin.onMethodCall(MethodCall("stopTracking", null), result) }

        assertEquals(2, result.successes)
        assertEquals(2, context.stoppedServices.size)
        assertFalse(TrackingConfig.isTrackingEnabled(context))
    }
}
