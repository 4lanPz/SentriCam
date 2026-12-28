import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'almacen.dart';
import 'cuadricula.dart';
import 'importar.dart';
import 'modelos.dart';
import 'pin.dart';
import 'registro.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Registro.iniciar();
  final previo = FlutterError.onError;
  FlutterError.onError = (d) {
    Registro.anotar('error', d.exceptionAsString());
    previo?.call(d);
  };
  PlatformDispatcher.instance.onError = (e, _) {
    Registro.anotar('error', '$e');
    return false;
  };
  WidgetsBinding.instance.addObserver(_Ciclo());
  unawaited(_salidasPrevias());
  unawaited(_vigilarAndroid());
  MediaKit.ensureInitialized();
  WakelockPlus.enable(); // evita que la TV active el protector de pantalla
  // En tablets y celulares oculta las barras del sistema; en la TV no hay.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  final config = await Almacen.cargar();
  anotarConfig(config);
  runApp(AppCamaras(config: config));
}

/// Por qué terminó la ejecución anterior según Android (Android 11 o más):
/// fallo nativo, sin memoria, "forzar detención", etc.
Future<void> _salidasPrevias() async {
  try {
    final lista = await _canal
        .invokeListMethod<Map<dynamic, dynamic>>('salidasPrevias')
        .timeout(const Duration(seconds: 5));
    if (lista == null || lista.isEmpty) {
      Registro.anotar('salida', 'Android no informa salidas anteriores');
      return;
    }
    for (final s in lista) {
      Registro.anotar(
          'salida',
          'proceso anterior pid ${s['pid']}: ${s['motivo']} '
              '(estado ${s['estado']}, importancia ${s['importancia']}, '
              'hora ${s['hora']}, RSS ${s['rss']} kB, PSS ${s['pss']} kB) '
              '${s['descripcion'] ?? ''}');
    }
  } catch (e) {
    Registro.anotar('salida', 'no se pudo leer ApplicationExitInfo: $e');
  }
}

/// Anota cuando la app pasa a segundo plano o vuelve (TV dormida, otra app).
class _Ciclo with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState estado) {
    Registro.anotar('app', 'ciclo de vida: ${estado.name}');
  }

  /// Android avisa que se está quedando sin memoria (antes de cerrar apps).
  @override
  void didHaveMemoryPressure() {
    Registro.anotar('app', 'el sistema avisó presión de memoria');
  }
}

const _canal = MethodChannel('sentricam/diagnostico');

/// Uptime y memoria del sistema por el canal nativo (cada minuto) y la traza
/// de la excepción Java que mató la ejecución anterior, si la hubo. Todo es
/// opcional: en cualquier versión de Android que no lo permita no pasa nada.
Future<void> _vigilarAndroid() async {
  try {
    final traza = await _canal
        .invokeMethod<String>('excepcionPrevia')
        .timeout(const Duration(seconds: 5));
    if (traza != null && traza.trim().isNotEmpty) {
      Registro.anotar('salida',
          '== traza de la excepción Java que cerró la ejecución anterior ==');
      for (final l in traza.split('\n').take(60)) {
        if (l.trim().isNotEmpty) Registro.anotar('salida', '  $l');
      }
    }
  } catch (_) {}
  Future<void> leer() async {
    try {
      final d = await _canal
          .invokeMapMethod<dynamic, dynamic>('sistema')
          .timeout(const Duration(seconds: 5));
      if (d != null) Registro.datosAndroid(d);
    } catch (_) {}
  }

  await leer();
  Timer.periodic(const Duration(minutes: 1), (_) => leer());
}

/// Resumen de la configuración para el registro, sin usuarios ni claves.
void anotarConfig(ConfigApp? c) {
  if (c == null) {
    Registro.anotar('config', 'sin configuración');
    return;
  }
  Registro.anotar(
      'config',
      '${c.dvrs.length} DVR, ${c.porPagina} por página, '
          'liviana ${c.substream}, completa alta ${c.completaAlta}, '
          'hardware ${c.hardware}, rotación ${c.rotacionSegundos} s');
  Registro.registrarDestinos(
      [for (final d in c.dvrs) (host: d.host, puerto: d.puerto)]);
  for (final d in c.dvrs) {
    Registro.anotar('config',
        '  ${d.nombre} (${d.host}:${d.puerto}): ${d.camaras.length} cámaras');
  }
}

/// Con el control remoto hay que ver de lejos qué está seleccionado: lo que
/// tiene el foco se pinta en ámbar (botones con fondo ámbar e ícono negro).
ThemeData _tema() {
  final base = ThemeData.dark(useMaterial3: true);
  const acento = Colors.amber;
  bool enfocado(Set<WidgetState> s) => s.contains(WidgetState.focused);
  // null = el color normal del botón.
  final resaltar = ButtonStyle(
    backgroundColor:
        WidgetStateProperty.resolveWith((s) => enfocado(s) ? acento : null),
    foregroundColor: WidgetStateProperty.resolveWith(
        (s) => enfocado(s) ? Colors.black : null),
    iconColor: WidgetStateProperty.resolveWith(
        (s) => enfocado(s) ? Colors.black : null),
  );
  return base.copyWith(
    // Listas (p. ej. "¿Qué cámaras ver?" y "Administrar DVRs").
    focusColor: acento.withValues(alpha: 0.4),
    iconButtonTheme: IconButtonThemeData(style: resaltar),
    textButtonTheme: TextButtonThemeData(style: resaltar),
    elevatedButtonTheme: ElevatedButtonThemeData(style: resaltar),
    filledButtonTheme: FilledButtonThemeData(style: resaltar),
    outlinedButtonTheme: OutlinedButtonThemeData(style: resaltar),
  );
}

class AppCamaras extends StatelessWidget {
  final ConfigApp? config;
  const AppCamaras({super.key, this.config});

  @override
  Widget build(BuildContext context) {
    final c = config;
    final Widget inicio;
    if (c == null) {
      inicio = const PantallaImportar();
    } else if (c.pin != null) {
      inicio = PantallaPin(
        pinCorrecto: c.pin!,
        alAcertar: (ctx) => Navigator.of(ctx).pushReplacement(
          MaterialPageRoute(builder: (_) => PantallaCuadricula(config: c)),
        ),
      );
    } else {
      inicio = PantallaCuadricula(config: c);
    }

    return MaterialApp(
      title: 'SentriCam',
      debugShowCheckedModeBanner: false,
      theme: _tema(),
      // El botón central del control remoto funciona como "aceptar".
      shortcuts: {
        ...WidgetsApp.defaultShortcuts,
        const SingleActivator(LogicalKeyboardKey.select):
            const ActivateIntent(),
      },
      home: inicio,
    );
  }
}
