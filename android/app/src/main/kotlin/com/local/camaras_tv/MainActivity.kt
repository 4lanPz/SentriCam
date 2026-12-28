package com.local.camaras_tv

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import java.io.File
import java.io.PrintWriter
import java.io.StringWriter
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        guardarExcepciones()
        super.onCreate(savedInstanceState)
    }

    /// Guarda la traza de una excepción no controlada para leerla al arrancar
    /// (el historial de Android solo dice "excepción", sin la traza).
    private fun guardarExcepciones() {
        val previo = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { hilo, error ->
            try {
                val texto = StringWriter()
                error.printStackTrace(PrintWriter(texto))
                File(cacheDir, "ultima_excepcion.txt").writeText(
                    "hilo: ${hilo.name}\nhora: ${java.util.Date()}\n$texto")
            } catch (_: Throwable) {
            }
            previo?.uncaughtException(hilo, error)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Solo diagnóstico: por qué terminó la ejecución anterior (Android 11+).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "sentricam/diagnostico")
            .setMethodCallHandler { llamada, resultado ->
                when (llamada.method) {
                    "salidasPrevias" -> resultado.success(salidasPrevias())
                    "excepcionPrevia" -> resultado.success(excepcionPrevia())
                    "sistema" -> resultado.success(datosSistema())
                    else -> resultado.notImplemented()
                }
            }
    }

    private fun excepcionPrevia(): String? {
        val f = File(cacheDir, "ultima_excepcion.txt")
        if (!f.exists()) return null
        return try {
            f.readText().also { f.delete() }
        } catch (e: Exception) {
            null
        }
    }

    /// Lo que los /proc ya no dejan leer en Android 10 o más.
    private fun datosSistema(): Map<String, Any?> {
        val gestor = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo()
        gestor.getMemoryInfo(info)
        return mapOf(
            "uptimeMin" to (SystemClock.elapsedRealtime() / 60000).toInt(),
            "disponibleMB" to (info.availMem / 1048576),
            "totalMB" to (info.totalMem / 1048576),
            "umbralMB" to (info.threshold / 1048576),
            "memoriaBaja" to info.lowMemory,
            "sdk" to Build.VERSION.SDK_INT,
        )
    }

    private fun salidasPrevias(): List<Map<String, Any?>> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return emptyList()
        val gestor = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val formato = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.US)
        return try {
            gestor.getHistoricalProcessExitReasons(null, 0, 6).map { s ->
                mapOf(
                    "pid" to s.pid,
                    "motivo" to motivo(s.reason),
                    "estado" to s.status,
                    "importancia" to s.importance,
                    "hora" to formato.format(Date(s.timestamp)),
                    "rss" to s.rss,
                    "pss" to s.pss,
                    "descripcion" to s.description,
                )
            }
        } catch (e: Exception) {
            emptyList()
        }
    }

    private fun motivo(codigo: Int): String = when (codigo) {
        ApplicationExitInfo.REASON_ANR -> "ANR (la app dejó de responder)"
        ApplicationExitInfo.REASON_CRASH -> "excepción no controlada (Java)"
        ApplicationExitInfo.REASON_CRASH_NATIVE -> "FALLO NATIVO (crash en código C/C++)"
        ApplicationExitInfo.REASON_DEPENDENCY_DIED -> "murió una dependencia"
        ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "uso excesivo de recursos"
        ApplicationExitInfo.REASON_EXIT_SELF -> "la app se cerró sola"
        ApplicationExitInfo.REASON_INITIALIZATION_FAILURE -> "falló al iniciar"
        ApplicationExitInfo.REASON_LOW_MEMORY -> "sin memoria (lo cerró el sistema)"
        ApplicationExitInfo.REASON_PERMISSION_CHANGE -> "cambio de permisos"
        ApplicationExitInfo.REASON_SIGNALED -> "terminado por señal (kill)"
        ApplicationExitInfo.REASON_USER_REQUESTED -> "el usuario forzó la detención"
        ApplicationExitInfo.REASON_USER_STOPPED -> "usuario detuvo la app"
        ApplicationExitInfo.REASON_OTHER -> "otro motivo"
        else -> "desconocido ($codigo)"
    }
}
