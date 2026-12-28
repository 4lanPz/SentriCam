import 'dart:async';

import 'package:media_kit/media_kit.dart';

import 'registro.dart';

/// Experimento de control para cuando todas las cámaras fallan en milisegundos
/// con "Failed to recognize file format".
///
/// Con un reproductor aparte (sin video) se abren dos direcciones locales donde
/// no hay nada escuchando:
///  - `rtsp://127.0.0.1:9/...`: si mpv responde "conexión rechazada", su
///    demultiplexor de red funciona y el problema es de algo propio del DVR;
///    si sigue diciendo "Failed to recognize file format" al instante, mpv ya
///    no puede abrir NADA y su estado interno está roto.
///  - `http://127.0.0.1:9/...`: lo mismo para otro protocolo.
/// No toca la red local ni los DVR (solo el propio equipo).
class ControlMpv {
  ControlMpv._();

  static int _veces = 0;
  static Duration? _ultima;
  static bool _enCurso = false;

  /// Máximo 3 por ejecución y uno cada 30 minutos.
  static Future<void> ejecutar(String motivo) async {
    final u = _ultima;
    if (_enCurso ||
        _veces >= 3 ||
        (u != null && Registro.ahora - u < const Duration(minutes: 30))) {
      return;
    }
    _enCurso = true;
    _veces++;
    _ultima = Registro.ahora;
    Registro.anotar('control', '== experimento de control ($motivo) ==');
    Player? p;
    try {
      p = Player(
          configuration: const PlayerConfiguration(logLevel: MPVLogLevel.v));
      final nativo = p.platform;
      if (nativo is! NativePlayer) {
        Registro.anotar('control', 'plataforma sin NativePlayer: no aplica');
        return;
      }
      await nativo.setProperty('network-timeout', '3');
      await nativo.setProperty('demuxer-lavf-o', 'timeout=3000000');
      await nativo.setProperty('aid', 'no');
      for (final url in const [
        'rtsp://127.0.0.1:9/control',
        'http://127.0.0.1:9/control',
      ]) {
        final lineas = <String>[];
        final sub = p.stream.log.listen((l) {
          if (lineas.length < 30) {
            lineas.add('${l.level} ${l.prefix}: ${l.text}');
          }
        });
        final t0 = Registro.ahora;
        nativo.isPlayingStateChangeAllowed = true;
        await nativo.command(['loadfile', url]);
        await Future<void>.delayed(const Duration(seconds: 4));
        final ms = (Registro.ahora - t0).inMilliseconds;
        await sub.cancel();
        Registro.anotar(
            'control', '$url -> ${lineas.length} líneas de mpv en $ms ms:');
        for (final l in lineas) {
          Registro.anotar('control', '  $l');
        }
        try {
          await p.stop();
        } catch (_) {}
      }
    } catch (e) {
      Registro.anotar('control', 'el experimento falló: $e');
    } finally {
      try {
        await p?.dispose();
      } catch (_) {}
      _enCurso = false;
      Registro.anotar('control', '== fin del experimento ==');
    }
  }
}
