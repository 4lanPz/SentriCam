import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import 'control_mpv.dart';
import 'registro.dart';

/// Un reproductor de mpv con su salida de video.
class _Reproductor {
  final int numero;
  final bool hardware;
  final Player player;
  final VideoController controller;
  _Reproductor(this.numero, this.hardware, this.player, this.controller);
}

/// Reproductores que se reutilizan durante toda la vida de la app.
///
/// Por qué: media_kit no libera del todo un reproductor destruido. Con el
/// cambio automático de página la cuadrícula creaba y destruía ~77 por hora
/// (la última página tiene menos cámaras), y tras ~500 la TV ya no podía
/// abrir ninguna conexión: cada cámara fallaba en milisegundos con "Failed to
/// recognize file format" (en pantalla, "Reading plaintext playlist").
/// Así se crean como máximo los que se ven a la vez (cuadrícula + pantalla
/// completa) y nunca se destruyen.
class _Grupo {
  static final _libres = <_Reproductor>[];
  static int creados = 0;

  static _Reproductor tomar(bool hardware) {
    final i = _libres.indexWhere((r) => r.hardware == hardware);
    if (i >= 0) return _libres.removeAt(i);
    // Cambió el modo de decodificación: los del otro modo ya no sirven.
    // Pasa solo al cambiar esa opción, así que destruirlos es aceptable.
    for (final r in _libres) {
      r.player.dispose();
    }
    _libres.clear();
    creados++;
    final p = Player(
      // "v" (detallado) solo para el registro de diagnóstico: se guarda en un
      // búfer corto por cuadro y solo se escribe si la apertura falla de
      // golpe (ver _alFalloRapido). Los mensajes del cuadro usan solo avisos
      // y errores (ver _registros).
      configuration: const PlayerConfiguration(logLevel: MPVLogLevel.v),
    );
    final c = VideoController(
      p,
      configuration:
          VideoControllerConfiguration(enableHardwareAcceleration: hardware),
    );
    return _Reproductor(creados, hardware, p, c);
  }

  /// Lo deja libre para otro cuadro; stop() suelta la conexión y el
  /// decodificador. Si otro cuadro lo toma antes, su stop/open va después
  /// (media_kit los encola).
  static void devolver(_Reproductor r) {
    _libres.add(r);
    r.player.stop().catchError((_) {});
  }
}

/// Reproduce un flujo RTSP y se reconecta solo si se cae.
/// Si cambia [url] (otra página de la cuadrícula), reutiliza el mismo
/// reproductor en vez de crear uno nuevo: es más rápido y liviano.
/// Para no pedirle a la TV varios decodificadores de golpe (algunas se cuelgan
/// o se reinician), cada cuadro abre su video tras [retraso].
/// Importante: nunca imprimir la URL en logs, contiene la contraseña.
/// Los mensajes que se muestran en pantalla pasan por [_sanear] para quitar
/// la URL y la contraseña antes de mostrarse.
class VistaCamara extends StatefulWidget {
  final String url;
  final String nombre;

  /// Espera antes de abrir el video, contada después de detener el anterior.
  final Duration retraso;

  /// false = decodificación por software (ver `ConfigApp.hardware`).
  final bool hardware;

  /// Hilos del decodificador por software; null = los que decida mpv.
  final int? hilosSoftware;

  const VistaCamara({
    super.key,
    required this.url,
    required this.nombre,
    this.retraso = Duration.zero,
    this.hardware = true,
    this.hilosSoftware,
  });

  @override
  State<VistaCamara> createState() => _VistaCamaraState();
}

class _VistaCamaraState extends State<VistaCamara> {
  static const _limiteSinImagen = Duration(seconds: 20);
  static const _limiteTrasFallo = Duration(seconds: 30);

  /// Al crearse, el reproductor que se cerró antes (la cuadrícula o la
  /// pantalla completa) puede estar liberando todavía su decodificador.
  static const _esperaAlCrear = Duration(milliseconds: 600);

  /// Cada cuánto se revisa que el video siga avanzando (ver [_vigilar]).
  static const _pasoVigia = Duration(seconds: 10);

  late final _Reproductor _r;
  Player get _player => _r.player;
  VideoController get _controller => _r.controller;

  /// true desde que se pidió abrir la cámara actual. Los eventos que llegan
  /// antes son del video anterior (el reproductor se reutiliza) y no cuentan
  /// como imagen.
  bool _abierto = false;
  final _subs = <StreamSubscription>[];
  Timer? _reintento;
  Timer? _limite;
  Timer? _gracia;
  Timer? _vigia;

  /// Posición del video en la revisión anterior; null = aún sin medir en esta
  /// apertura.
  Duration? _posicionVista;
  bool _avanzaba = false;
  bool _cargando = true;
  bool _conError = false;
  bool _sinReintento = false;
  bool _preparado = false;
  int _apertura = 0;

  /// Fallos seguidos de este cuadro sin llegar a mostrar imagen. Sirve para
  /// espaciar los reintentos (ver [_programarReintento]).
  static final _fallosPorUrl = <String, int>{};
  int get _fallosSeguidos => _fallosPorUrl[widget.url] ?? 0;
  set _fallosSeguidos(int n) {
    if (n == 0) {
      _fallosPorUrl.remove(widget.url);
    } else {
      if (_fallosPorUrl.length > 300) _fallosPorUrl.clear();
      _fallosPorUrl[widget.url] = n;
    }
  }

  String? _errorMpv;
  final _registros = <String>[];

  Duration? _inicioApertura;

  /// Últimas líneas de mpv (todos los niveles) de la apertura actual.
  final _detalleMpv = <String>[];
  static int _volcados = 0;
  static Duration? _ultimoVolcado;

  /// Usuario y clave de la dirección actual, para quitarlos del registro.
  Set<String> get _secretos {
    final info = Uri.tryParse(widget.url)?.userInfo ?? '';
    final s = <String>{};
    for (final parte in info.split(':')) {
      if (parte.isEmpty) continue;
      s.add(parte);
      s.add(Uri.decodeComponent(parte));
    }
    if (info.isNotEmpty) s.add(info);
    return s;
  }

  void _anotar(String texto) =>
      Registro.anotar('rep${_r.numero}', '${widget.nombre}: $texto', _secretos);

  @override
  void initState() {
    super.initState();
    _r = _Grupo.tomar(widget.hardware);
    Registro.reproductores++;
    Registro.reproductoresCreados = _Grupo.creados;
    _anotar('cuadro toma el reproductor (en uso: ${Registro.reproductores}, '
        'creados: ${_Grupo.creados})');
    _iniciar();
  }

  Future<void> _iniciar() async {
    final nativo = _player.platform;
    if (nativo is NativePlayer) {
      final opciones = {
        // TCP evita imagen gris o cortada; sin caché para menor retraso.
        'rtsp-transport': 'tcp',
        'cache': 'no',
        'network-timeout': '10',
        // Sin audio: no se decodifica lo que nunca se escucha.
        'aid': 'no',
        // Arranque rápido: analiza el flujo 0,5 s en vez de ~5 s antes de mostrar
        // imagen (mismos valores base que el perfil low-latency de mpv).
        'demuxer-lavf-analyzeduration': '0.5',
        // timeout (en microsegundos): mpv no le pasa "network-timeout" a RTSP,
        // y sin él un DVR que se apaga de golpe (corte de luz, cable) deja la
        // lectura esperando para siempre, sin error ni fin del video.
        'demuxer-lavf-o': 'fflags=+nobuffer,timeout=10000000',
        'video-latency-hacks': 'yes',
        // Tope de memoria por cámara (por defecto mpv permite ~150 MB).
        'demuxer-max-bytes': '2MiB',
        'demuxer-max-back-bytes': '0',
        // Por software, varias cámaras con todos los hilos cada una saturan la CPU.
        if (!widget.hardware && widget.hilosSoftware != null)
          'vd-lavc-threads': '${widget.hilosSoftware}',
      };
      for (final o in opciones.entries) {
        await nativo.setProperty(o.key, o.value);
      }
    }

    // media_kit también emite "error" por fallas menores del decodificador
    // (típicas en los primeros cuadros de un RTSP). Con imagen se ignoran;
    // sin imagen se espera un poco antes de darlo por fallido.
    _subs.add(_player.stream.error.listen((e) {
      _anotar('error: $e');
      if (!_abierto) return; // del video anterior
      if (e.contains('Failed to recognize')) _alFalloRapido();
      _errorMpv = e;
      if (!_cargando) return;
      // Cuadros dañados al empezar (típicos con red lenta o pérdida de datos):
      // no es un fallo de conexión, se espera el primer cuadro sano hasta el
      // límite de tiempo en vez de reconectar a los 4 s.
      if (_esErrorDeVideo(e)) {
        Registro.contarError('video con errores de decodificación');
        return;
      }
      if (_errorDeAcceso) {
        _programarReintento();
      } else {
        _gracia ??= Timer(const Duration(seconds: 4), () {
          _gracia = null;
          if (mounted && _cargando) _programarReintento();
        });
      }
    }));
    _subs.add(_player.stream.log.listen((l) {
      _guardarDetalle(l);
      // Detalle fino: solo se escribe si esta apertura falla de golpe.
      if (l.level == 'v' || l.level == 'debug' || l.level == 'trace') return;
      _anotar('mpv ${l.level} ${l.prefix}: ${l.text}');
      if (!_abierto) return;
      // "VO: ..." = mpv ya armó la salida de video con el primer cuadro. Es la
      // señal más fiable: el ancho no avisa si la cámara anterior tenía la
      // misma resolución.
      // "VO: [null]" es la salida sin imagen: la imagen llega con "VO: [gpu]".
      if (l.prefix == 'cplayer' &&
          l.text.startsWith('VO:') &&
          !l.text.contains('[null]')) {
        _revisarImagen(avanzo: true);
      }
      if (l.level == 'error' || l.level == 'fatal' || l.level == 'warn') {
        _registros.add(l.text);
        if (_registros.length > 8) _registros.removeAt(0);
      }
    }));
    _subs.add(_player.stream.completed.listen((fin) {
      if (!fin || !_abierto) return;
      _anotar('fin del video');
      _programarReintento();
    }));
    _subs.add(_player.stream.width.listen((_) => _revisarImagen()));
    _subs.add(_player.stream.buffering.listen((_) => _revisarImagen()));
    // El ancho solo avisa si cambia; al pasar a otra cámara de igual resolución
    // la señal de imagen nueva es que la posición avanza desde cero.
    _subs.add(_player.stream.position.listen((p) {
      if (p > Duration.zero) _revisarImagen(avanzo: true);
    }));

    _preparado = true;
    _vigia = Timer.periodic(_pasoVigia, (_) => _vigilar());
    _abrir(espera: _esperaAlCrear);
  }

  void _guardarDetalle(PlayerLog l) {
    _detalleMpv.add('${l.level} ${l.prefix}: ${l.text}');
    if (_detalleMpv.length > 120) _detalleMpv.removeAt(0);
  }

  /// La apertura falló en menos de 2 s con "Failed to recognize": no hubo
  /// tiempo de hablar con el DVR. Es el fallo que deja todos los cuadros en
  /// error hasta reiniciar la TV; aquí se guarda todo lo que mpv dijo y se
  /// prueba la red desde esta misma TV.
  void _alFalloRapido() {
    final i = _inicioApertura;
    if (i == null) return;
    final ahora = Registro.ahora;
    if (ahora - i > const Duration(seconds: 2)) return;
    final u = _ultimoVolcado;
    // Con miles de fallos seguidos solo se vuelcan unos pocos, espaciados.
    if (_volcados >= 40 ||
        (u != null && ahora - u < const Duration(seconds: 30))) {
      return;
    }
    _volcados++;
    _ultimoVolcado = ahora;
    _anotar('--- detalle de la apertura que falló en '
        '${(ahora - i).inMilliseconds} ms '
        '(${_detalleMpv.length} líneas de mpv) ---');
    _anotar('estado del proceso al fallar${Registro.instantanea()}');
    Registro.anotarCenso('al fallar ${widget.nombre}');
    // Mensajes de la propia app en el sistema (libc, MediaCodec...): máximo
    // uno cada 5 min y 12 por ejecución.
    Registro.volcarLogcat('al fallar ${widget.nombre}');
    // Experimento de control con un reproductor aparte (máx 3 por ejecución).
    unawaited(ControlMpv.ejecutar('al fallar ${widget.nombre}'));
    for (final l in List<String>.of(_detalleMpv)) {
      // Por si algún nivel detallado trae la cabecera de autenticación.
      if (l.toLowerCase().contains('authorization')) continue;
      _anotar('  detalle $l');
    }
  }

  /// Prueba desde esta TV si llega al DVR (ver `Registro.sondear`) y, cuando
  /// termina, repinta el mensaje del cuadro con el resultado.
  Future<void> _sondearRed({bool forzar = false}) async {
    final uri = Uri.tryParse(widget.url);
    if (uri == null || uri.host.isEmpty) return;
    await Registro.sondear(uri.host, uri.hasPort ? uri.port : 554,
        motivo: 'tras fallo de ${widget.nombre}', forzar: forzar);
    if (mounted && _conError) setState(() {});
  }

  /// Video congelado: con imagen en pantalla, la posición dejó de avanzar
  /// entre dos revisiones. Pasa cuando el DVR o la red se caen sin cerrar la
  /// conexión; ahí no llega ni error ni fin del video, así que se reconecta
  /// desde aquí. Solo cuenta si antes sí avanzaba.
  void _vigilar() {
    if (!mounted || _cargando || _conError) return;
    final p = _player.state.position;
    final anterior = _posicionVista;
    _posicionVista = p;
    if (anterior == null) return;
    if (p != anterior) {
      _avanzaba = true;
    } else if (_avanzaba) {
      _anotar('video congelado 10 s: reconecta');
      _abrir();
    }
  }

  @override
  void didUpdateWidget(VistaCamara anterior) {
    super.didUpdateWidget(anterior);
    if (anterior.url != widget.url) {
      _reintento?.cancel();
      _sinReintento = false;
      if (_preparado) _abrir();
    }
  }

  /// Solo cuenta mientras se espera la primera imagen de la apertura actual;
  /// así un evento tardío de un flujo caído no cancela la reconexión.
  void _revisarImagen({bool avanzo = false}) {
    final w = _player.state.width ?? 0;
    if ((w > 0 || avanzo) && mounted && _cargando && _abierto) {
      final i = _inicioApertura;
      final ms = i == null ? '?' : '${(Registro.ahora - i).inMilliseconds}';
      _anotar('imagen OK en $ms ms (ancho $w)');
      if (i != null) {
        Registro.tiempoImagen((Registro.ahora - i).inMilliseconds);
      }
      _limite?.cancel();
      _gracia?.cancel();
      _gracia = null;
      _reintento?.cancel();
      _fallosSeguidos = 0;
      setState(() {
        _cargando = false;
        _conError = false;
        _errorMpv = null;
        _registros.clear();
      });
    }
  }

  Future<void> _abrir({Duration espera = Duration.zero}) async {
    if (!mounted) return;
    final apertura = ++_apertura;
    _abierto = false;
    _gracia?.cancel();
    _gracia = null;
    _reintento?.cancel();
    _limite?.cancel();
    _errorMpv = null;
    _registros.clear();
    _posicionVista = null;
    _avanzaba = false;
    setState(() {
      _cargando = true;
      _conError = false;
    });
    // stop() deja la posición en cero: así se detecta la imagen de la cámara
    // nueva. También libera el decodificador antes de pedir el siguiente.
    await _player.stop();
    // Si mientras tanto se pidió otra cámara, esa apertura manda.
    if (!mounted || apertura != _apertura) return;
    final total = espera + widget.retraso;
    if (total > Duration.zero) {
      await Future<void>.delayed(total);
      if (!mounted || apertura != _apertura) return;
    }
    // Tras un fallo se espera más (30 s): en una red lenta el primer cuadro
    // puede tardar y reconectar a los 20 s solo reinicia la espera.
    _limite =
        Timer(_fallosSeguidos > 0 ? _limiteTrasFallo : _limiteSinImagen, () {
      if (mounted && _cargando) {
        _anotar('${_fallosSeguidos > 0 ? 30 : 20} s sin imagen');
        _programarReintento();
      }
    });
    _inicioApertura = Registro.ahora;
    _errorMpv = null;
    _registros.clear();
    _detalleMpv.clear();
    _abierto = true;
    // Registro.limpiar quita el usuario y la clave: queda rtsp://***@IP/ruta.
    _anotar('abre ${widget.url} (apertura $apertura)');
    try {
      final nativo = _player.platform;
      if (nativo is NativePlayer) {
        // Abre la dirección directo con mpv. Player.open() de media_kit la
        // escribe antes en un archivo temporal y mpv lo lee como lista; así se
        // evita ese paso (menos disco y menos ruido en el registro). OJO: se
        // probó como causa de la falla "Failed to recognize file format" en
        // milisegundos y NO lo era: la falla sigue igual con esta apertura.
        // stop() apaga estos avisos de estado; sin ellos "completed" no llega.
        nativo.isPlayingStateChangeAllowed = true;
        await nativo.setProperty('pause', 'no');
        await nativo.command(['loadfile', widget.url]);
      } else {
        await _player.open(Media(widget.url));
      }
    } catch (e) {
      _anotar('open falló: $e');
      rethrow;
    }
  }

  /// Cuadros dañados o referencias perdidas de h264/hevc: el DVR sí responde,
  /// pero llegan datos incompletos.
  static bool _esErrorDeVideo(String e) {
    final t = e.toLowerCase();
    // Con "(hardware decoding)" falló el decodificador de la TV, no el flujo.
    if (t.contains('hardware decoding')) return false;
    return t.contains('error while decoding') ||
        t.contains('bytestream') ||
        t.contains('could not find ref') ||
        t.contains('concealing') ||
        t.contains('missing reference') ||
        t.contains('corrupt');
  }

  bool get _errorDeAcceso {
    final t = _textoTecnico().toLowerCase();
    return t.contains('401') ||
        t.contains('unauthorized') ||
        t.contains('authorization failed');
  }

  String _textoTecnico() =>
      [..._registros, if (_errorMpv != null) _errorMpv!].join(' ');

  void _programarReintento() {
    if (!mounted || _sinReintento || (_reintento?.isActive ?? false)) return;
    // Con usuario o contraseña mal no se reintenta: el DVR bloquea la cuenta
    // tras varios intentos fallidos.
    _anotar('cuadro en error: "${_explicar()}" / ${_detalle() ?? '-'}');
    Registro.contarError(_explicar());
    // Para distinguir red de decodificador: ¿la TV llega al DVR?
    _sondearRed();
    if (_errorDeAcceso) {
      _limite?.cancel();
      setState(() {
        _conError = true;
        _sinReintento = true;
      });
      return;
    }
    setState(() => _conError = true);
    // Reintentos cada vez más espaciados (4, 8, 15 y luego 30 s): con la red o
    // el DVR caídos no se golpea a cada rato, y al volver se reconecta rápido.
    const pasos = [4, 8, 15, 30];
    final s = pasos[_fallosSeguidos.clamp(0, pasos.length - 1)];
    _fallosSeguidos++;
    _reintento = Timer(Duration(seconds: s), _abrir);
  }

  /// Quita del texto la URL, el usuario y la contraseña.
  String _sanear(String texto) {
    var t = texto.replaceAll(widget.url, '[URL]');
    final info = Uri.tryParse(widget.url)?.userInfo ?? '';
    final secretos = <String>{};
    for (final parte in info.split(':')) {
      if (parte.isEmpty) continue;
      secretos.add(parte);
      secretos.add(Uri.decodeComponent(parte));
    }
    if (info.isNotEmpty) secretos.add(info);
    for (final s in secretos) {
      t = t.replaceAll(s, '***');
    }
    t = t.replaceAll(RegExp(r'rtsp://\S+', caseSensitive: false), 'rtsp://…');
    t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
    return t.length > 140 ? '${t.substring(0, 140)}…' : t;
  }

  /// Traduce el error técnico a algo que se pueda actuar.
  String _explicar() {
    final t = _textoTecnico().toLowerCase();
    if (_errorDeAcceso) {
      return 'Usuario o contraseña rechazados (o este equipo quedó bloqueado ~30 min por intentos fallidos)';
    }
    // La sonda propia de la TV manda: mpv casi siempre termina con "Failed to
    // recognize file format" aunque la causa sea que no hay red.
    final uriDvr = Uri.tryParse(widget.url);
    final host = uriDvr?.host ?? '';
    final puertoDvr = (uriDvr != null && uriDvr.hasPort) ? uriDvr.port : 554;
    if (host.isNotEmpty && Registro.alcanzable(host, puertoDvr) == false) {
      return 'La TV no llega al DVR (sin ruta o sin respuesta): revisa la red';
    }
    if (t.contains('403') || t.contains('forbidden')) {
      return 'El usuario no tiene permiso para ver este canal';
    }
    if (t.contains('404') || t.contains('not found')) {
      return 'Ese canal no existe en el DVR';
    }
    if (t.contains('refused')) {
      return 'Conexión rechazada: revisa la IP y el puerto RTSP';
    }
    if (t.contains('unreachable') || t.contains('no route')) {
      return 'No hay ruta al DVR: revisa la red y la IP';
    }
    // "timeout" a secas no sirve: va escrito en la dirección de cada intento.
    if (t.contains('timed out')) {
      return 'El DVR no responde (tiempo agotado)';
    }
    if (t.contains('bandwidth') || t.contains('unavailable')) {
      return 'El DVR no aceptó otra conexión de video (ocupado o en su límite)';
    }
    if (t.contains('reset by peer') || t.contains('broken pipe')) {
      return 'El DVR cortó la conexión';
    }
    if (_esErrorDeVideo(t)) {
      return 'El video llega dañado o incompleto (red lenta o con pérdida de datos)';
    }
    if (t.contains('codec') || t.contains('decoder')) {
      return 'No se pudo decodificar el video de esta cámara';
    }
    return 'No se pudo abrir la cámara';
  }

  /// Texto técnico para mostrar bajo el motivo. mpv termina casi todo fallo
  /// con un "Failed to recognize file format" que no dice nada: se prefiere
  /// la línea anterior, que trae la respuesta del DVR.
  String? _detalle() {
    bool generico(String r) => r.toLowerCase().contains('recognize');
    for (final r in _registros.reversed) {
      if (!generico(r)) return r;
    }
    return _registros.isNotEmpty ? _registros.last : _errorMpv;
  }

  @override
  void dispose() {
    _reintento?.cancel();
    _limite?.cancel();
    _gracia?.cancel();
    _vigia?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    Registro.reproductores--;
    _anotar('cuadro suelta el reproductor (en uso: ${Registro.reproductores})');
    // Nunca se destruye: vuelve al grupo para el próximo cuadro.
    _Grupo.devolver(_r);
    super.dispose();
  }

  Widget _mensaje() {
    final crudo = _detalle();
    final titulo = _explicar();
    final detalle = crudo == null ? null : _sanear(crudo);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.videocam_off, color: Colors.white54, size: 32),
            const SizedBox(height: 4),
            Text(
              titulo,
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 13),
            ),
            if (detalle != null)
              Text(
                detalle,
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white54, fontSize: 10),
              ),
            Text(
              _sinReintento
                  ? 'No se reintenta solo, para no bloquear la cuenta del DVR'
                  : 'Reintentando…',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white38, fontSize: 10),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Colors.black),
        Video(
          controller: _controller,
          controls: NoVideoControls,
          fill: Colors.black,
          // Estira la imagen al cuadro completo aunque la cámara sea 4:3 o 16:9.
          fit: BoxFit.fill,
        ),
        // Fondo negro opaco: al reutilizar el reproductor no debe verse la
        // última imagen de la cámara anterior bajo el nombre de la nueva.
        if (_conError)
          ColoredBox(color: Colors.black, child: _mensaje())
        else if (_cargando)
          // Sin animación: 9 o 16 ruedas girando cuestan en una TV antigua.
          const ColoredBox(
            color: Colors.black,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.videocam, color: Colors.white24, size: 28),
                  SizedBox(height: 4),
                  Text('Conectando…',
                      style: TextStyle(color: Colors.white54, fontSize: 11)),
                ],
              ),
            ),
          ),
        Positioned(
          left: 8,
          bottom: 6,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            color: Colors.black54,
            child: Text(
              widget.nombre,
              style: const TextStyle(color: Colors.white, fontSize: 14),
            ),
          ),
        ),
      ],
    );
  }
}
