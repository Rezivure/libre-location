package io.rezivure.libre_location

import android.content.Context
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.loader.FlutterLoader
import io.flutter.view.FlutterCallbackInformation
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.Mockito.*
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28], manifest = Config.NONE)
class HeadlessCallbackDispatcherTest {
    private lateinit var context: Context
    private lateinit var loader: FlutterLoader

    @Before
    fun setUp() {
        context = RuntimeEnvironment.getApplication()
        loader = mock(FlutterLoader::class.java)
        FlutterInjector.reset()
        FlutterInjector.setInstance(FlutterInjector.Builder().setFlutterLoader(loader).build())
        HeadlessCallbackDispatcher.setCallbackHandles(context, 42L, 43L)
    }

    @After
    fun tearDown() {
        FlutterInjector.reset()
    }

    private fun startEngine(onReady: (Boolean) -> Unit) {
        HeadlessCallbackDispatcher::class.java.getDeclaredMethod(
            "ensureEngine", Context::class.java, Function1::class.java
        ).apply { isAccessible = true }.invoke(HeadlessCallbackDispatcher, context, onReady)
    }

    @Test
    fun `cold process loads Flutter before the native callback lookup`() {
        val ready = mutableListOf<Boolean>()
        val steps = mutableListOf<String>()
        doAnswer { steps.add("initialize"); null }.`when`(loader).startInitialization(context)
        doAnswer { steps.add("load"); null }.`when`(loader).ensureInitializationComplete(context, null)
        mockStatic(FlutterCallbackInformation::class.java).use { callbacks ->
            callbacks.`when`<FlutterCallbackInformation?> {
                FlutterCallbackInformation.lookupCallbackInformation(42L)
            }.thenAnswer {
                steps.add("lookup")
                null
            }

            startEngine { ready.add(it) }

            callbacks.verify { FlutterCallbackInformation.lookupCallbackInformation(42L) }
            assertEquals(listOf("initialize", "load", "lookup"), steps)
            assertEquals(listOf(false), ready)
        }
    }

    @Test
    fun `a native load error releases waiters and allows another attempt`() {
        doThrow(UnsatisfiedLinkError("test native load failure"))
            .`when`(loader).ensureInitializationComplete(context, null)
        val ready = mutableListOf<Boolean>()

        repeat(2) { startEngine { ready.add(it) } }

        assertEquals(listOf(false, false), ready)
        verify(loader, times(2)).ensureInitializationComplete(context, null)
    }
}
