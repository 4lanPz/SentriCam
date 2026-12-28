import 'dart:async';
import 'dart:io';

/// Versión que se anota al inicio del registro (mantener igual que
/// `pubspec.yaml`, o el `--build-name` de la compilación de prueba).
const versionApp = '1.3.0';

/// Registro de diagnóstico de la TV, para descargarlo como .txt desde la
/// página de configuración.
///
/// Nunca guarda contraseñas: cada línea pasa por [limpiar], que quita el
/// usuario y la clave de cualquier dirección. Quien anota algo con una URL
/// debe además pasar sus propios secretos en `secretos`.
///
/// Se guarda en memoria y, cada 15 s, en un archivo de la carpeta temporal
/// de la app (no sale de la TV y no entra en copias de seguridad). Así se
/// conserva lo de antes de un reinicio de la app. Se usan dos archivos de
/// hasta [_maxArchivo] cada uno: al llenarse el actual pasa a ser el anterior.
class Registro {
  Registro._();

  static const _maxArchivo = 4 * 1024 * 1024;
  static const _maxPendientes = 4000;

  static final _pendientes = <String>[];
  static Timer? _guardado;
  static File? _actual;
  static File? _anterior;
  static bool _iniciado = false;

  /// Reloj para medir duraciones: no salta si la TV corrige su hora (la hora de
  /// pared, `DateTime.now()`, ya se vio pasar de 2023 a 2026) y solo se usa
  /// para fechar las líneas del registro.
  static final _reloj = Stopwatch()..start();
  static Duration get ahora => _reloj.elapsed;

  static Future<void> iniciar() async {
    if (_iniciado) return;
    _iniciado = true;
    try {
      final dir = Directory('${Directory.systemTemp.path}/registro');
      await dir.create(recursive: true);
      _actual = File('${dir.path}/registro.txt');
      _anterior = File('${dir.path}/registro.anterior.txt');
    } catch (_) {
      // Sin archivo solo se pierde lo de antes de reiniciar la app.
    }
    final previo = await _ultimaLineaPrevia();
    _guardado = Timer.periodic(const Duration(seconds: 15), (_) => guardar());
    anotar('app', '===== Inicio de SentriCam $versionApp =====');
    // Cuándo se registró algo por última vez: si la TV estuvo apagada, el
    // hueco entre esa hora y este arranque es el tiempo que estuvo fuera. La
    // hora de la TV puede estar mal si perdió la corriente (ver el salto).
    anotar('app', 'último registro antes de este arranque: $previo');
    // Lo que había en disco antes de arrancar: delata archivos que se
    // acumularon en una ejecución anterior.
    anotar('app',
        'al iniciar${sistema()}${memoriaVirtual()}${_carpetaDatos()}${memoriaLibre()}');
    unawaited(anotarEquipo());
    // Restos del logcat de la propia app (incluye la ejecución anterior):
    // si murió por un fallo nativo, aquí queda el "Fatal signal".
    unawaited(volcarLogcat('al arrancar (restos de la ejecución anterior)',
        lineas: 300, nivel: 'W', soloEstePid: false, forzar: true));
    _estado = Timer.periodic(const Duration(minutes: 5), (_) => anotarEstado());
    _ultimoLatido = ahora;
    _latido = Timer.periodic(const Duration(seconds: 1), (_) => _medirLatido());
    _salud = Timer.periodic(const Duration(minutes: 2), (_) => _revisarSalud());
    Timer(const Duration(seconds: 20), _revisarSalud);
    _revisarRed();
    _red = Timer.periodic(const Duration(seconds: 30), (_) => _revisarRed());
  }

  static Timer? _latido, _salud, _red;
  static Duration? _ultimoLatido;
  static Duration? _ultimoAvisoLento;
  static String _redAnterior = '';

  /// Hora de la última línea que dejó la ejecución anterior (en el archivo).
  static Future<String> _ultimaLineaPrevia() async {
    try {
      final f = _actual;
      if (f == null || !await f.exists()) return 'ninguno (primer arranque)';
      final len = await f.length();
      if (len == 0) return 'ninguno';
      final raf = await f.open();
      try {
        final desde = len > 4096 ? len - 4096 : 0;
        await raf.setPosition(desde);
        final bytes = await raf.read(len - desde);
        final lineas = String.fromCharCodes(bytes)
            .split('\n')
            .where((l) => l.trim().isNotEmpty)
            .toList();
        if (lineas.isEmpty) return 'ninguno';
        final u = lineas.last;
        return u.substring(0, u.length < 19 ? u.length : 19);
      } finally {
        await raf.close();
      }
    } catch (_) {
      return 'no se pudo leer';
    }
  }

  /// Un reloj de 1 s: si llega muy tarde, la app estuvo lenta o suspendida (TV
  /// dormida, CPU saturada). Así se ve cuánto duró y a qué hora.
  static void _medirLatido() {
    final ahoraMono = ahora;
    final antes = _ultimoLatido;
    _ultimoLatido = ahoraMono;
    if (antes == null) return;
    final ms = (ahoraMono - antes).inMilliseconds;
    if (ms < 2500) return;
    if (ms > 30000) {
      anotar('lento',
          'la app estuvo detenida ${(ms / 1000).round()} s (TV dormida o proceso congelado)');
      return;
    }
    final u = _ultimoAvisoLento;
    if (u != null && ahoraMono - u < const Duration(seconds: 10)) return;
    _ultimoAvisoLento = ahoraMono;
    anotar('lento',
        'la app se atrasó ${(ms / 1000).toStringAsFixed(1)} s (CPU saturada o TV lenta)$_carga');
  }

  static String get _carga {
    try {
      final v = File('/proc/loadavg').readAsStringSync().split(' ');
      return ', carga ${v.take(3).join(' ')}';
    } catch (_) {
      return '';
    }
  }

  /// Interfaces de red con IPv4: avisa cuando la TV pierde o cambia de red.
  static Future<void> _revisarRed() async {
    try {
      final lista = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      final t = [
        for (final i in lista)
          if (i.addresses.isNotEmpty)
            '${i.name} ${i.addresses.map((a) => a.address).join(',')}',
      ]..sort();
      final texto =
          t.isEmpty ? 'SIN RED (ninguna interfaz con IP)' : t.join(' | ');
      if (texto != _redAnterior) {
        anotar(
            'red',
            _redAnterior.isEmpty
                ? 'red de la TV: $texto'
                : 'la red de la TV cambió: $texto (antes: $_redAnterior)');
        _redAnterior = texto;
      }
    } catch (e) {
      anotar('red', 'no se pudo leer las interfaces: $e');
    }
  }

  /// DVR a vigilar, por "host:puerto". Se actualiza cada vez que cambia la
  /// configuración (arranque, guardar, eliminar un DVR).
  static final hosts = <String, ({String host, int puerto})>{};

  static void registrarDestinos(Iterable<({String host, int puerto})> lista) {
    hosts
      ..clear()
      ..addEntries(lista.map((d) => MapEntry('${d.host}:${d.puerto}', d)));
    // Resultados de destinos que ya no existen no sirven.
    _sondas.removeWhere((k, _) => !hosts.containsKey(k));
  }

  /// Último resultado de la sonda TCP por "host:puerto".
  static final _sondas = <String, ({bool ok, String detalle, Duration hora})>{};

  /// true/false según la última sonda de ese destino; null si no hay dato
  /// reciente (menos de 3 minutos).
  static bool? alcanzable(String host, int puerto) {
    final s = _sondas['$host:$puerto'];
    if (s == null || ahora - s.hora > const Duration(minutes: 3)) return null;
    return s.ok;
  }

  static final _enCurso = <String>{};

  /// Prueba TCP (y un OPTIONS sin contraseña) desde esta TV al DVR. Como mucho
  /// una cada 20 s por destino, salvo [forzar].
  static Future<void> sondear(String host, int puerto,
      {String motivo = '', bool forzar = false}) async {
    final clave = '$host:$puerto';
    final prev = _sondas[clave];
    if (!forzar &&
        prev != null &&
        ahora - prev.hora < const Duration(seconds: 20)) {
      return;
    }
    if (!_enCurso.add(clave)) return;
    final t0 = ahora;
    int ms() => (ahora - t0).inMilliseconds;
    var ok = false;
    String detalle;
    try {
      final s = await Socket.connect(host, puerto,
          timeout: const Duration(seconds: 3));
      final conecto = ms();
      try {
        s.write('OPTIONS rtsp://$host:$puerto/ RTSP/1.0\r\nCSeq: 1\r\n'
            'User-Agent: SentriCam\r\n\r\n');
        final datos = await s.first.timeout(const Duration(seconds: 3));
        final linea = String.fromCharCodes(datos).split('\n').first.trim();
        ok = true;
        detalle =
            'TCP conectó en $conecto ms; OPTIONS respondió "$linea" a los ${ms()} ms';
      } catch (e) {
        ok = true; // el puerto abre: la red llega al DVR
        detalle = 'TCP conectó en $conecto ms, pero OPTIONS falló: $e';
      } finally {
        s.destroy();
      }
    } catch (e) {
      detalle = 'TCP a $host:$puerto falló a los ${ms()} ms: $e';
    } finally {
      _enCurso.remove(clave);
    }
    _sondas[clave] = (ok: ok, detalle: detalle, hora: ahora);
    // Solo se anota si cambió el estado o hay un motivo (fallo de cámara).
    if (prev == null || prev.ok != ok || motivo.isNotEmpty) {
      anotar(
          'red',
          '${motivo.isEmpty ? 'vigilancia' : motivo}: DVR $host:$puerto '
              '${ok ? 'alcanzable' : 'NO alcanzable'}. $detalle');
    }
  }

  static void _revisarSalud() {
    for (final d in hosts.values) {
      sondear(d.host, d.puerto, forzar: true);
    }
  }

  // ------------------------------------------------------------ logcat

  static int _volcadosLogcat = 0;
  static Duration? _ultimoLogcat;

  /// Copia al registro las últimas líneas del logcat de esta app. Android solo
  /// deja leer los mensajes de la propia app (no los del sistema): sirven los
  /// avisos de libc/mpv/MediaCodec y el "Fatal signal" de un fallo nativo.
  /// Con [soloEstePid] solo salen los de este proceso; sin él, también los de
  /// ejecuciones anteriores que aún queden en el buffer del sistema.
  static Future<void> volcarLogcat(String motivo,
      {int lineas = 200,
      String nivel = 'I',
      bool soloEstePid = true,
      bool forzar = false}) async {
    final u = _ultimoLogcat;
    if (!forzar &&
        (_volcadosLogcat >= 12 ||
            (u != null && ahora - u < const Duration(minutes: 5)))) {
      return;
    }
    _volcadosLogcat++;
    _ultimoLogcat = ahora;
    for (final buffer in const ['main', 'crash']) {
      try {
        final r = await Process.run('/system/bin/logcat', [
          '-b',
          buffer,
          '-d',
          '-v',
          'threadtime',
          '-t',
          '$lineas',
          if (soloEstePid) '--pid=$pid',
          '*:$nivel',
        ]).timeout(const Duration(seconds: 8));
        final salida = (r.stdout as String)
            .split('\n')
            .where((l) => l.trim().isNotEmpty && !l.startsWith('---'))
            .toList();
        final err = (r.stderr as String).trim();
        anotar(
            'logcat',
            '== $motivo [$buffer, nivel $nivel+, ${salida.length} líneas'
                '${err.isEmpty ? '' : ', stderr: $err'}] ==');
        for (final l in salida) {
          anotar('logcat', l.length > 320 ? l.substring(0, 320) : l);
        }
      } catch (e) {
        anotar('logcat', '$motivo: no se pudo leer el buffer $buffer: $e');
      }
    }
  }

  // ------------------------------------------------------------- censo

  /// Qué contiene el proceso: hilos por nombre, archivos abiertos por tipo,
  /// límites, mayores reservas de memoria y estado de los sockets TCP. Sirve
  /// para ver QUÉ se acumula cuando un total (hilos, fds) parece normal.
  static void anotarCenso(String motivo) {
    final partes = <String>[];
    try {
      final hilos = <String, int>{};
      for (final d in Directory('/proc/self/task').listSync()) {
        try {
          final n = File('${d.path}/comm').readAsStringSync().trim();
          hilos[n] = (hilos[n] ?? 0) + 1;
        } catch (_) {}
      }
      final top = hilos.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      partes.add(
          'hilos por nombre: ${top.take(10).map((e) => '${e.key}=${e.value}').join(', ')}');
    } catch (_) {}
    try {
      final tipos = <String, int>{};
      for (final d in Directory('/proc/self/fd').listSync()) {
        String t;
        try {
          final dest = Link(d.path).targetSync();
          if (dest.startsWith('socket:')) {
            t = 'socket';
          } else if (dest.startsWith('pipe:')) {
            t = 'tubería';
          } else if (dest.startsWith('anon_inode:')) {
            t = dest.replaceFirst('anon_inode:', 'anon:');
          } else if (dest.startsWith('/dev/')) {
            t = dest;
          } else {
            t = 'archivo';
          }
        } catch (_) {
          t = '?';
        }
        tipos[t] = (tipos[t] ?? 0) + 1;
      }
      partes.add(
          'archivos abiertos por tipo: ${tipos.entries.map((e) => '${e.key}=${e.value}').join(', ')}');
    } catch (_) {}
    try {
      for (final l in File('/proc/self/limits').readAsLinesSync()) {
        if (l.startsWith('Max open files') ||
            l.startsWith('Max processes') ||
            l.startsWith('Max address space')) {
          partes.add(l.replaceAll(RegExp(r'\s{2,}'), ' | '));
        }
      }
    } catch (_) {}
    try {
      final tam = <String, int>{};
      for (final l in File('/proc/self/maps').readAsLinesSync()) {
        final c = l.split(RegExp(r'\s+'));
        final rango = c[0].split('-');
        final bytes =
            int.parse(rango[1], radix: 16) - int.parse(rango[0], radix: 16);
        var nombre = c.length > 5 ? c.sublist(5).join(' ') : '[anon]';
        // Se agrupa por archivo o por etiqueta, sin la ruta larga.
        nombre = nombre.split('/').last;
        tam[nombre] = (tam[nombre] ?? 0) + bytes;
      }
      final top = tam.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      partes.add(
          'mayores reservas MB: ${top.take(8).map((e) => '${e.key}=${e.value ~/ 1048576}').join(', ')}');
    } catch (_) {}
    try {
      final estados = <String, int>{};
      const nombres = {
        '01': 'establecidas',
        '02': 'SYN_SENT',
        '06': 'TIME_WAIT',
        '08': 'CLOSE_WAIT',
        '0A': 'escuchando',
      };
      for (final f in ['/proc/net/tcp', '/proc/net/tcp6']) {
        final lineas = File(f).readAsLinesSync().skip(1);
        for (final l in lineas) {
          final c = l.trim().split(RegExp(r'\s+'));
          if (c.length > 3) {
            final n = nombres[c[3]] ?? c[3];
            estados[n] = (estados[n] ?? 0) + 1;
          }
        }
      }
      partes.add(
          'sockets TCP del sistema: ${estados.entries.map((e) => '${e.key}=${e.value}').join(', ')}');
    } catch (e) {
      partes.add('sockets TCP: no se pueden leer');
    }
    anotar('censo', '$motivo: ${partes.join(' || ')}');
  }

  static final _tiemposImagen = <int>[];

  /// Cuánto tardó una cámara en mostrar imagen. En cada estado (5 min) se
  /// resume: mediana, máximo y cuántas pasaron de 10 s (red o DVR lentos).
  static void tiempoImagen(int ms) {
    _tiemposImagen.add(ms);
    if (_tiemposImagen.length > 2000) _tiemposImagen.removeAt(0);
  }

  static String _resumenImagen() {
    if (_tiemposImagen.isEmpty) return '';
    final v = List<int>.of(_tiemposImagen)..sort();
    _tiemposImagen.clear();
    final lentas = v.where((x) => x > 10000).length;
    return ', tiempo hasta la imagen (últimos 5 min): ${v.length} cámaras, '
        'mediana ${v[v.length ~/ 2]} ms, p90 ${v[(v.length * 0.9).floor().clamp(0, v.length - 1)]} ms, '
        'máx ${v.last} ms, más de 10 s: $lentas';
  }

  /// Contadores de errores por tipo desde que arrancó la app (para el estado).
  static final _errores = <String, int>{};
  static void contarError(String tipo) =>
      _errores[tipo] = (_errores[tipo] ?? 0) + 1;

  static Timer? _estado;

  /// Reproductores de video vivos ahora (los lleva `VistaCamara`).
  static int reproductores = 0;

  /// Reproductores creados desde que arrancó la app. Con el grupo de
  /// reproductores reutilizables debe quedarse fijo (cuadrícula + 1).
  static int reproductoresCreados = 0;

  /// Archivos y conexiones abiertos por la app, e hilos. Si suben sin parar,
  /// algo no se está liberando. Solo existe en Android/Linux.
  static String _recursos() {
    try {
      final fd = Directory('/proc/self/fd').listSync().length;
      final hilos = RegExp(r'Threads:\s+(\d+)')
              .firstMatch(File('/proc/self/status').readAsStringSync())
              ?.group(1) ??
          '?';
      return ', archivos abiertos $fd, hilos $hilos'
          '${memoriaVirtual()}${_carpetaDatos()}';
    } catch (_) {
      return '';
    }
  }

  /// Archivos que hay en la carpeta de datos de la app (`files/`, donde
  /// media_kit crea sus archivos temporales) y cuántos son ocultos `.src`.
  /// Si crecen con las horas, algo no los está borrando.
  static String _carpetaDatos() {
    try {
      final dir = Directory('${Directory.systemTemp.parent.path}/files');
      if (!dir.existsSync()) return '';
      var total = 0, ocultos = 0, bytes = 0;
      for (final e in dir.listSync(followLinks: false)) {
        total++;
        if (e.uri.pathSegments.last.startsWith('.')) ocultos++;
        if (e is File) bytes += e.lengthSync();
      }
      return ', carpeta files: $total archivos ($ocultos ocultos, $bytes bytes)';
    } catch (_) {
      return '';
    }
  }

  /// Memoria del sistema tal como la informa el kernel, sin convertir.
  static String memoriaLibre() {
    try {
      final t = File('/proc/meminfo').readAsStringSync();
      String v(String k) =>
          RegExp('$k:\\s+(\\d+) kB').firstMatch(t)?.group(1) ?? '?';
      return ', meminfo kB: total ${v('MemTotal')}, '
          'disponible ${v('MemAvailable')}, libre ${v('MemFree')}';
    } catch (_) {
      return '';
    }
  }

  /// Identifica el proceso y cuánto lleva encendida la TV. Si el pid se repite
  /// tras "reiniciar la app", Android no mató el proceso y las bibliotecas de
  /// video conservan su estado; si el tiempo encendida se reinicia, fue la TV.
  static String sistema() {
    try {
      final seg = double.parse(
          File('/proc/uptime').readAsStringSync().split(' ').first);
      return ', pid $pid, TV encendida hace ${(seg / 60).round()} min';
    } catch (_) {
      // Android 10 o más no deja leer /proc/uptime: se usa el dato que da
      // Android por el canal nativo (ver `datosAndroid`).
      final m = _uptimeMin;
      return m == null
          ? ', pid $pid'
          : ', pid $pid, TV encendida hace $m min (según Android)';
    }
  }

  static int? _uptimeMin;
  static String _memoriaAndroid = '';

  /// Datos que solo Android da a la app (los /proc están bloqueados en
  /// Android 10 o más): minutos encendida y memoria del sistema.
  static void datosAndroid(Map<dynamic, dynamic> d) {
    final up = d['uptimeMin'];
    if (up is int) _uptimeMin = up;
    _memoriaAndroid = ', Android: disponible ${d['disponibleMB']} MB de '
        '${d['totalMB']} MB (umbral de cierre ${d['umbralMB']} MB, '
        'memoria baja: ${d['memoriaBaja'] == true ? 'SÍ' : 'no'}, '
        'SDK ${d['sdk']})';
  }

  /// Memoria virtual del proceso. En una TV de 32 bits (armeabi-v7a) el
  /// proceso solo puede reservar unos 3 GB de direcciones: si el tamaño virtual
  /// se acerca a eso, mpv deja de poder abrir nada aunque la memoria real
  /// (residente) se vea estable. También cuenta los mapas de memoria.
  static String memoriaVirtual() {
    try {
      final t = File('/proc/self/status').readAsStringSync();
      String mb(String k) {
        final m = RegExp('$k:\\s+(\\d+) kB').firstMatch(t);
        return m == null ? '?' : '${int.parse(m.group(1)!) ~/ 1024}';
      }

      var mapas = '?';
      try {
        mapas = '${File('/proc/self/maps').readAsLinesSync().length}';
      } catch (_) {}
      return ', memoria virtual MB: tamaño ${mb('VmSize')} '
          '(pico ${mb('VmPeak')}), datos ${mb('VmData')}, '
          'residente ${mb('VmRSS')}, mapas $mapas';
    } catch (_) {
      return '';
    }
  }

  /// Todo lo del sistema de una vez, para anotarlo al fallar una apertura.
  static String instantanea() => '${sistema()}${_recursos()}${memoriaLibre()}';

  /// Datos del equipo (marca, modelo, procesador, Android, 32 o 64 bits).
  /// Solo se leen las propiedades de la lista: nada de número de serie ni
  /// identificadores personales.
  static Future<void> anotarEquipo() async {
    try {
      final r = await Process.run('/system/bin/getprop', const <String>[])
          .timeout(const Duration(seconds: 5));
      final props = <String, String>{};
      for (final l in (r.stdout as String).split('\n')) {
        final m = RegExp(r'^\[(.+?)\]: \[(.*)\]$').firstMatch(l.trim());
        if (m != null) props[m.group(1)!] = m.group(2)!;
      }
      const claves = [
        'ro.product.manufacturer',
        'ro.product.brand',
        'ro.product.model',
        'ro.product.device',
        'ro.product.board',
        'ro.board.platform',
        'ro.hardware',
        'ro.hardware.chipname',
        'ro.soc.manufacturer',
        'ro.soc.model',
        'ro.build.version.release',
        'ro.build.version.sdk',
        'ro.build.version.security_patch',
        'ro.product.cpu.abi',
        'ro.product.cpu.abilist',
        'ro.product.cpu.abilist32',
        'ro.product.cpu.abilist64',
        'ro.build.fingerprint',
        'ro.config.low_ram',
        'dalvik.vm.heapsize',
      ];
      final partes = [
        for (final k in claves)
          if ((props[k] ?? '').isNotEmpty) '$k=${props[k]}',
      ];
      anotar('equipo', partes.join(', '));
    } catch (e) {
      anotar('equipo', 'no se pudo leer getprop: $e');
    }
    try {
      final t = File('/proc/cpuinfo').readAsStringSync();
      final nucleos =
          RegExp(r'^processor\s*:', multiLine: true).allMatches(t).length;
      Set<String> valores(String clave) => {
            for (final m in RegExp('^$clave\\s*:\\s*(.+)\$', multiLine: true)
                .allMatches(t))
              m.group(1)!.trim(),
          };
      final frecuencias = <String>{};
      for (var i = 0; i < nucleos && i < 16; i++) {
        try {
          final khz =
              File('/sys/devices/system/cpu/cpu$i/cpufreq/cpuinfo_max_freq')
                  .readAsStringSync()
                  .trim();
          frecuencias.add('${int.parse(khz) ~/ 1000} MHz');
        } catch (_) {}
      }
      anotar(
          'equipo',
          'procesador: $nucleos núcleos, modelo ${valores('model name')}, '
              'hardware ${valores('Hardware')}, '
              'implementador ${valores('CPU implementer')}, '
              'parte ${valores('CPU part')}, '
              'frecuencia máxima $frecuencias, '
              'características ${valores('Features').join(' | ').split(' ').length} marcas');
    } catch (e) {
      anotar('equipo', 'no se pudo leer cpuinfo: $e');
    }
    anotar('equipo', 'Dart ${Platform.version}');
  }

  /// Memoria del proceso y reproductores vivos: delata si algo se acumula
  /// con las horas.
  static void anotarEstado() {
    var mb = '?';
    try {
      mb = (ProcessInfo.currentRss / (1024 * 1024)).toStringAsFixed(0);
    } catch (_) {}
    final errs = _errores.entries.map((e) => '${e.key}: ${e.value}').join('; ');
    unawaited(Future(() => anotarCenso('estado')));
    anotar(
        'estado',
        'memoria $mb MB, reproductores en uso $reproductores, '
            'creados $reproductoresCreados${sistema()}${_recursos()}'
            '${memoriaLibre()}$_memoriaAndroid$_carga${_resumenImagen()}'
            '${errs.isEmpty ? '' : ', errores de cámara desde el inicio -> $errs'}');
  }

  /// Quita el usuario y la clave de las direcciones (`rtsp://u:c@ip` queda
  /// `rtsp://***@ip`) y cada secreto que se pase.
  static String limpiar(String texto, [Iterable<String> secretos = const []]) {
    var t = texto.replaceAllMapped(
        RegExp(r'([a-z][a-z0-9+.-]*://)[^/\s@]*@', caseSensitive: false),
        (m) => '${m[1]}***@');
    // Una clave de 1-2 caracteres taparía números de las IP; dentro de una
    // dirección ya la quitó la línea anterior.
    for (final s in secretos) {
      if (s.length >= 3) t = t.replaceAll(s, '***');
    }
    return t.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
  }

  static void anotar(String origen, String texto,
      [Iterable<String> secretos = const []]) {
    final h = DateTime.now();
    String d2(int n) => n.toString().padLeft(2, '0');
    final hora = '${h.year}-${d2(h.month)}-${d2(h.day)} '
        '${d2(h.hour)}:${d2(h.minute)}:${d2(h.second)}.'
        '${h.millisecond.toString().padLeft(3, '0')}';
    _pendientes.add('$hora [$origen] ${limpiar(texto, secretos)}');
    if (_pendientes.length > _maxPendientes) {
      _pendientes.removeRange(0, _pendientes.length - _maxPendientes);
    }
  }

  static bool _guardando = false;

  /// Pasa lo pendiente al archivo.
  static Future<void> guardar() async {
    final f = _actual;
    if (f == null || _guardando || _pendientes.isEmpty) return;
    _guardando = true;
    final lineas = List<String>.of(_pendientes);
    _pendientes.clear();
    try {
      if (await f.exists() && await f.length() > _maxArchivo) {
        await f.rename(_anterior!.path);
      }
      await f.writeAsString('${lineas.join('\n')}\n',
          mode: FileMode.append, flush: true);
    } catch (_) {
      // Si el archivo falla, las líneas vuelven a memoria.
      _pendientes.insertAll(0, lineas);
    } finally {
      _guardando = false;
    }
  }

  /// Todo el registro: el archivo anterior, el actual y lo que falta guardar.
  static Future<String> texto() async {
    await guardar();
    final partes = <String>[];
    for (final f in [_anterior, _actual]) {
      try {
        if (f != null && await f.exists()) partes.add(await f.readAsString());
      } catch (_) {}
    }
    partes.add(_pendientes.join('\n'));
    return partes.where((p) => p.isNotEmpty).join('\n');
  }

  static void detener() {
    _guardado?.cancel();
    _estado?.cancel();
    _latido?.cancel();
    _salud?.cancel();
    _red?.cancel();
  }
}
