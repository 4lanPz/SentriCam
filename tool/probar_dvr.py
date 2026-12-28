#!/usr/bin/env python3
"""Diagnóstico rápido de un DVR Hikvision desde la PC (solo desarrollo; no entra al APK).

Uso:
  python tool/probar_dvr.py 192.168.1.64 -u visor
  python tool/probar_dvr.py 192.168.1.64 -u visor --canal 3 --rtsp 554
  python tool/probar_dvr.py 192.168.1.64 --puertos 554,8000,10554
  python tool/probar_dvr.py 192.168.1.64 -u visor --escanear   (busca RTSP en todos los puertos)
  python tool/probar_dvr.py 192.168.1.64 -u visor --grabaciones --canal 2 [--dia 2026-09-29] [--hora 14:30] [--vlc]
  python tool/probar_dvr.py 192.168.1.64 -u visor --simultaneas 9 --registro   (abre 9 cámaras a la vez, como la TV)
  python tool/probar_dvr.py 192.168.1.64 -u visor --repetir 20 --registro      (para fallas que van y vienen)

Qué hace, en orden:
  0. Identifica el equipo por su página web (servidor, título), sin credenciales.
  1. Prueba puertos y dice cuál habla RTSP (no necesita contraseña).
  2. Con -u pide la contraseña (oculta, nunca se imprime ni se guarda) y prueba el
     acceso web (ISAPI): usuario/clave y nombres de los canales.
  3. Pide el video por RTSP como lo hace la app (TCP) y mide cuánto tarda en llegar.
  5. Con --grabaciones: busca lo grabado del canal ese día, prueba el video de la
     grabación y la pausa.
  6. Con --simultaneas N: abre N cámaras a la vez y las deja abiertas, como una
     página de la cuadrícula. Las que fallen se vuelven a probar solas.
  7. Con --repetir N: pide el video del canal N veces y anota la hora de cada una.
Con --registro guarda todo lo que sale en pantalla en un archivo .log (sin la contraseña).
Solo librería estándar de Python 3.
"""
import argparse
import atexit
import base64
import collections
import concurrent.futures
import datetime
import getpass
import hashlib
import http.client
import ipaddress
import os
import re
import socket
import subprocess
import sys
import threading
import time
import uuid

PUERTOS_COMUNES = [554, 8554, 10554, 555, 7070, 8000, 80, 8080, 443]


def md5(s):
    return hashlib.md5(s.encode("latin-1")).hexdigest()


# ---------------------------------------------------------------- puertos

def hablar(host, puerto, datos, espera=3.0):
    """Envía bytes y devuelve lo que responda; None si no se pudo conectar."""
    try:
        s = socket.create_connection((host, puerto), timeout=espera)
    except OSError:
        return None
    buf = b""
    try:
        s.sendall(datos)
        s.settimeout(espera)
        while len(buf) < 4096:
            d = s.recv(4096)
            if not d:
                break
            buf += d
            if b"\r\n\r\n" in buf:
                break
    except OSError:
        # Timeout o conexión cortada por el DVR: se devuelve lo que llegó (posiblemente nada).
        pass
    finally:
        s.close()
    return buf


def clasificar(host, p):
    """Devuelve (habla_rtsp, descripción) para un puerto."""
    r = hablar(host, p, f"OPTIONS rtsp://{host}:{p}/ RTSP/1.0\r\nCSeq: 1\r\n\r\n".encode())
    if r is None:
        return False, "cerrado o sin respuesta"
    if r.startswith(b"RTSP/"):
        return True, "RTSP   <-- este habla video"
    if r.startswith(b"HTTP/"):
        return False, "servicio web (HTTP), no es video"
    if not r:
        return False, "abre pero no contesta o corta la conexión (típico del puerto de servidor/SDK de iVMS)"
    return False, "responde algo que no es RTSP ni HTTP"


def buscar_puerto_rtsp(host, puertos):
    print(f"== 1. Buscando el puerto de video (RTSP) en {host} ==")
    encontrado = None
    for p in puertos:
        es_rtsp, texto = clasificar(host, p)
        print(f"  {p:>5}: {texto}")
        if es_rtsp:
            encontrado = encontrado or p
    return encontrado


def escanear(host):
    """Busca todos los puertos TCP abiertos y clasifica cada uno."""
    print(f"== 1. Escaneando todos los puertos de {host} (tarda 1-2 minutos) ==")

    def abierto(p):
        try:
            with socket.create_connection((host, p), timeout=0.35):
                return p
        except OSError:
            return None

    abiertos = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=250) as ex:
        for p in ex.map(abierto, range(1, 65536), chunksize=128):
            if p:
                abiertos.append(p)
    print(f"  Puertos abiertos: {', '.join(map(str, abiertos)) or 'ninguno'}")
    encontrado = None
    for p in abiertos:
        es_rtsp, texto = clasificar(host, p)
        print(f"  {p:>5}: {texto}")
        if es_rtsp:
            encontrado = encontrado or p
    return encontrado


def identificar(host, puerto_http):
    """Muestra qué servidor web tiene el equipo (sin credenciales), para saber qué es."""
    print(f"== 0. Identificando el equipo (web en el puerto {puerto_http}) ==")
    try:
        c = http.client.HTTPConnection(host, puerto_http, timeout=6)
        try:
            c.request("GET", "/")
            r = c.getresponse()
            cuerpo = r.read(65536).decode("utf-8", "replace")
            print(f"  Respuesta: {r.status}   Servidor: {r.getheader('Server') or '(no lo indica)'}")
            if r.getheader("Location"):
                print(f"  Redirige a: {r.getheader('Location')}")
        finally:
            c.close()
    except (OSError, http.client.HTTPException):
        print("  La web no respondió.")
        return
    titulo = re.search(r"<title[^>]*>(.*?)</title>", cuerpo, re.I | re.S)
    if titulo:
        print(f"  Título de la página: {titulo.group(1).strip()[:80]}")
    pistas = [p for p in ("hikvision", "hiwatch", "webcomponents", "activex", "ocx", "plugin",
                          "doc/page", "login.asp", "psia", "isapi", "dahua", "xvr", "nvr", "dvr")
              if p in cuerpo.lower()]
    if pistas:
        print(f"  Pistas en la página: {', '.join(pistas)}")
    m = re.search(r'(?:location(?:\.href)?\s*=|url=)\s*["\']?([^"\'>\s;]+)', cuerpo, re.I)
    if m:
        print(f"  La página envía a: {m.group(1)[:80]}")


# ------------------------------------------------------- autenticación
# Misma lógica que cabeceraAutorizacion() en lib/hikvision.dart, para que el
# script dé el mismo resultado que la app.

def _params(texto):
    return {k.lower(): (a if a or not b else b)
            for k, a, b in re.findall(r'(\w+)\s*=\s*(?:"([^"]*)"|([^\s,]+))', texto)}


def resumen_desafios(desafios):
    partes = []
    for d in desafios:
        esquema = d.strip().split(" ", 1)[0]
        if esquema.lower() == "digest":
            p = _params(d.strip()[6:])
            partes.append(f"Digest ({p.get('algorithm', 'MD5')}, qop={p.get('qop', 'ninguno')})")
        else:
            partes.append(esquema)
    return " | ".join(partes) or "(ninguno)"


class Autenticacion:
    """Calcula la cabecera Authorization (digest o basic) a partir del 401 del DVR."""

    ALGORITMOS = {"MD5", "MD5-SESS", "SHA-256", "SHA-256-SESS"}

    def __init__(self, usuario, clave):
        self.usuario, self.clave = usuario, clave
        self.p = None
        self.basic = False
        self.nc = 0

    def cargar(self, www_authenticate):
        self.p, self.basic = None, False
        for v in www_authenticate:
            t = v.strip()
            esquema = t.split(" ", 1)[0].lower()
            if esquema == "basic":
                self.basic = True
            elif esquema == "digest" and " " in t:
                p = _params(t.split(" ", 1)[1])
                alg = p.get("algorithm", "MD5").upper()
                if alg not in self.ALGORITMOS:
                    continue
                actual_md5 = self.p is None or self.p.get("algorithm", "MD5").upper().startswith("MD5")
                if self.p is None or (not actual_md5 and alg.startswith("MD5")):
                    self.p = p

    def disponible(self):
        return self.p is not None or self.basic

    def cabecera(self, metodo, uri):
        if self.p is None:
            return "Basic " + base64.b64encode(f"{self.usuario}:{self.clave}".encode()).decode()
        p = self.p
        alg = p.get("algorithm", "MD5").upper()
        fn = hashlib.sha256 if alg.startswith("SHA-256") else hashlib.md5

        def h(v):
            return fn(v.encode("utf-8")).hexdigest()

        cnonce = md5(str(time.time()))[:16]
        ha1 = h(f"{self.usuario}:{p.get('realm', '')}:{self.clave}")
        if alg.endswith("-SESS"):
            ha1 = h(f"{ha1}:{p.get('nonce', '')}:{cnonce}")
        ha2 = h(f"{metodo}:{uri}")
        base = (f'Digest username="{self.usuario}", realm="{p.get("realm", "")}", '
                f'nonce="{p.get("nonce", "")}", uri="{uri}"')
        con_qop = "auth" in [q.strip().lower() for q in p.get("qop", "").split(",")]
        if con_qop:
            self.nc += 1
            nc = f"{self.nc:08x}"
            resp = h(f"{ha1}:{p.get('nonce', '')}:{nc}:{cnonce}:auth:{ha2}")
        else:
            resp = h(f"{ha1}:{p.get('nonce', '')}:{ha2}")
        b = f'{base}, response="{resp}"'
        if "algorithm" in p:
            b += f", algorithm={p['algorithm']}"
        if "opaque" in p:
            b += f', opaque="{p["opaque"]}"'
        if con_qop:
            b += f', qop=auth, nc={nc}, cnonce="{cnonce}"'
        return b


# ------------------------------------------------------------------ web

def http_pedir(host, puerto, ruta, auth=None, datos=None, espera=8):
    """GET, o POST con XML si hay datos."""
    c = http.client.HTTPConnection(host, puerto, timeout=espera)
    headers = {"Authorization": auth} if auth else {}
    if datos is not None:
        headers["Content-Type"] = "application/xml"
    try:
        c.request("GET" if datos is None else "POST", ruta,
                  body=None if datos is None else datos.encode("utf-8"), headers=headers)
        r = c.getresponse()
        cuerpo = r.read(1024 * 1024).decode("utf-8", "replace")
        return r.status, r.headers.get_all("WWW-Authenticate") or [], cuerpo
    finally:
        c.close()


class No404(RuntimeError):
    pass


class Grave(RuntimeError):
    """Sin conexión o clave rechazada: probar otra consulta no ayuda."""


def consultar(host, puerto_http, usuario, clave, ruta, informar, datos=None, espera=8):
    """GET (o POST con XML si hay datos) autenticado; devuelve el cuerpo si responde 200."""
    metodo = "GET" if datos is None else "POST"
    try:
        estado, desafios, cuerpo = http_pedir(host, puerto_http, ruta, None, datos, espera)
        if estado == 401:
            if informar:
                print(f"  El DVR pide autenticación: {resumen_desafios(desafios)}")
            a = Autenticacion(usuario, clave)
            a.cargar(desafios)
            if a.disponible():
                estado, _, cuerpo = http_pedir(host, puerto_http, ruta, a.cabecera(metodo, ruta), datos, espera)
    except socket.timeout:
        raise Grave(f"{host}:{puerto_http} no respondió en {espera} s (el DVR está ocupado o colgado)")
    except (OSError, http.client.HTTPException):
        raise Grave(f"no se pudo conectar a {host}:{puerto_http} (revisa la IP, la red y el puerto HTTP)")
    if estado == 200:
        return cuerpo
    if estado == 401:
        raise Grave("usuario o contraseña incorrectos, o ESTE equipo está bloqueado por intentos "
                    "fallidos (el DVR bloquea por IP ~30 min)")
    if estado == 403:
        raise RuntimeError("el usuario no tiene permiso")
    if estado == 404:
        raise No404()
    if 300 <= estado < 400:
        raise RuntimeError(f"el DVR redirige la web (código {estado}), posiblemente a HTTPS")
    # ISAPI explica el error en <subStatusCode> (por ejemplo badXmlContent).
    detalle = etiqueta(cuerpo, "subStatusCode") or etiqueta(cuerpo, "statusString")
    raise RuntimeError(f"el DVR respondió con error {estado}" + (f" ({detalle})" if detalle else ""))


def etiqueta(xml, nombre):
    """Texto de la primera <nombre>...</nombre>, o '' si no está."""
    m = re.search(rf"<{nombre}(?:\s[^>]*)?>\s*([^<]*?)\s*</{nombre}>", xml or "")
    return m.group(1) if m else ""


def parsear_canales(xml, etiqueta):
    canales = {}
    for m in re.finditer(rf"<{etiqueta}(?:\s[^>]*)?>(.*?)</{etiqueta}>", xml, re.S):
        cuerpo = m.group(1)
        i = re.search(r"<id>\s*(\d+)\s*</id>", cuerpo)
        n = re.search(r"<name>(.*?)</name>", cuerpo, re.S)
        if i:
            nombre = (n.group(1) if n else "").strip()
            nombre = nombre.replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">")
            canales.setdefault(int(i.group(1)), nombre)
    return dict(sorted(canales.items()))


# Un DVR híbrido tiene entradas analógicas y además cámaras IP (con su propio
# número de canal); un NVR solo cámaras IP. Se consultan las dos y se juntan.
CONSULTAS_ISAPI = [
    ("/ISAPI/System/Video/inputs/channels", "VideoInputChannel", "Entradas analógicas (ISAPI)", "analógica"),
    ("/ISAPI/ContentMgmt/InputProxy/channels", "InputProxyChannel", "Cámaras IP (ISAPI)", "IP"),
]
CONSULTA_PSIA = ("/PSIA/System/Video/inputs/channels", "VideoInputChannel", "PSIA (modelo antiguo)", "analógica")


def probar_web(host, puerto_http, usuario, clave):
    """Devuelve {canal: (nombre, tipo)}; None si la clave o la conexión fallan."""
    print(f"\n== 2. Acceso web (puerto {puerto_http}) y canales ==")
    canales = {}
    respondio = False
    for i, (ruta, etiqueta, nombre, tipo) in enumerate(CONSULTAS_ISAPI + [CONSULTA_PSIA]):
        if i == len(CONSULTAS_ISAPI) and respondio:
            break  # PSIA solo si ISAPI no existe
        try:
            lista = parsear_canales(consultar(host, puerto_http, usuario, clave, ruta, i == 0), etiqueta)
        except No404:
            print(f"  {nombre}: no disponible (404)")
            continue
        except Grave as e:
            print(f"  FALLA: {e}")
            return None
        except RuntimeError as e:
            print(f"  {nombre}: {e}")
            continue
        respondio = True
        print(f"  {nombre}: {len(lista)} canales")
        for c, n in lista.items():
            canales.setdefault(c, (n, tipo))
    if canales:
        print(f"  OK: usuario y contraseña correctos. {len(canales)} canales en total:")
        for c, (n, tipo) in sorted(canales.items()):
            print(f"    {c:>3} [{tipo}] {n or '(sin nombre)'}")
        return dict(sorted(canales.items()))
    if respondio:
        print("  OK: usuario y contraseña correctos, pero el DVR no devolvió canales.")
        return {}
    print("  El DVR no permite consultar su lista de canales (modelo antiguo). En la app, "
          "escribe los números de canal a mano, por ejemplo \"1, 2, 3\".")
    return {}


def ip_de_esta_pc(host):
    """IP con la que esta PC le habla al DVR (el DVR bloquea y cuenta conexiones por IP)."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect((host, 9))
            return s.getsockname()[0]
    except OSError:
        return "desconocida"


def duracion(segundos):
    d, resto = divmod(int(segundos), 86400)
    h, resto = divmod(resto, 3600)
    return f"{d} d {h} h {resto // 60} min" if d else f"{h} h {resto // 60} min"


def leer_estado(host, puerto_http, usuario, clave, ruta, nombre):
    try:
        return consultar(host, puerto_http, usuario, clave, ruta, False)
    except No404:
        print(f"  {nombre}: este equipo no lo informa (404)")
    except RuntimeError as e:  # incluye Grave
        print(f"  {nombre}: {e}")
    return None


def videos_abiertos(host, puerto_http, usuario, clave, titulo="Videos abiertos ahora en el DVR"):
    """Cuántos videos está entregando el DVR y a qué IP. Devuelve el total, o None si no lo informa."""
    xml = leer_estado(host, puerto_http, usuario, clave, "/ISAPI/Streaming/status", "Videos abiertos")
    if not xml:
        return None
    por_ip = collections.Counter(re.findall(r"<ipAddress>\s*([^<\s]+)\s*</ipAddress>", xml))
    total = etiqueta(xml, "totalStreamingSessions") or str(sum(por_ip.values()))
    print(f"  {titulo}: {total}")
    for ip, n in por_ip.most_common():
        print(f"    {ip:<15} {n}")
    return int(total) if total.isdigit() else None


def estado_dvr(host, puerto_http, usuario, clave):
    """Modelo, tiempo encendido y cuántos videos tiene abiertos ahora. Solo lee."""
    print("\n== 2b. Estado del DVR ==")

    def leer(ruta, nombre):
        return leer_estado(host, puerto_http, usuario, clave, ruta, nombre)

    xml = leer("/ISAPI/System/deviceInfo", "Modelo")
    if xml:
        print(f"  Modelo: {etiqueta(xml, 'model') or '?'}   Firmware: {etiqueta(xml, 'firmwareVersion') or '?'} "
              f"{etiqueta(xml, 'firmwareReleasedDate')}")
    xml = leer("/ISAPI/System/status", "Tiempo encendido")
    if xml:
        encendido = etiqueta(xml, "deviceUpTime")
        if encendido.isdigit():
            print(f"  Encendido hace: {duracion(int(encendido))}  (si es poco, se reinició hace poco)")
        cpu, memoria = etiqueta(xml, "cpuUtilization"), etiqueta(xml, "memoryUsage")
        if cpu or memoria:
            print(f"  Procesador: {cpu or '?'} %   Memoria en uso: {memoria or '?'}")
    videos_abiertos(host, puerto_http, usuario, clave)


# ------------------------------------------------------------------- RTSP

class Rtsp:
    def __init__(self, host, puerto, espera=6):
        self.s = socket.create_connection((host, puerto), timeout=6)
        self.buf = b""
        self.cseq = 0
        self.espera = espera

    def _mas(self, timeout=None):
        self.s.settimeout(timeout or self.espera)
        d = self.s.recv(65536)
        if not d:
            raise ConnectionError("el DVR cerró la conexión")
        self.buf += d

    def pedir(self, metodo, uri, extra=None, auth=None):
        self.cseq += 1
        lineas = [f"{metodo} {uri} RTSP/1.0", f"CSeq: {self.cseq}", "User-Agent: probar_dvr"]
        if auth:
            lineas.append("Authorization: " + auth)
        for k, v in (extra or {}).items():
            lineas.append(f"{k}: {v}")
        self.s.sendall(("\r\n".join(lineas) + "\r\n\r\n").encode())
        return self._respuesta()

    def _saltar_interleaved(self):
        while self.buf[:1] == b"$":
            while len(self.buf) < 4:
                self._mas()
            n = int.from_bytes(self.buf[2:4], "big")
            while len(self.buf) < 4 + n:
                self._mas()
            self.buf = self.buf[4 + n:]

    def _respuesta(self):
        # Con el video corriendo (PAUSE, PLAY de nuevo) antes de la respuesta
        # pueden llegar paquetes de video: se saltan hasta ver la respuesta.
        while True:
            while not self.buf:
                self._mas()
            if self.buf[:1] == b"$":
                self._saltar_interleaved()
                continue
            if b"\r\n\r\n" in self.buf:
                break
            self._mas()
        cab, _, resto = self.buf.partition(b"\r\n\r\n")
        lineas = cab.decode("latin-1").split("\r\n")
        estado = lineas[0]
        headers = {}
        for l in lineas[1:]:
            if ":" in l:
                k, v = l.split(":", 1)
                headers.setdefault(k.strip().lower(), []).append(v.strip())
        largo = int((headers.get("content-length") or ["0"])[0])
        self.buf = resto
        while len(self.buf) < largo:
            self._mas()
        cuerpo, self.buf = self.buf[:largo], self.buf[largo:]
        return estado, headers, cuerpo.decode("latin-1")

    def medir_video(self, segundos=4.0):
        """Lee los paquetes intercalados (canal 0 = video RTP). Devuelve (bytes, t_primer_dato)."""
        inicio, total, primero = time.time(), 0, None
        limite = inicio + segundos
        while time.time() < limite:
            try:
                while len(self.buf) < 4:
                    self._mas(max(0.2, limite - time.time()))
                if self.buf[:1] != b"$":
                    self.buf = self.buf[1:]
                    continue
                n = int.from_bytes(self.buf[2:4], "big")
                while len(self.buf) < 4 + n:
                    self._mas(max(0.2, limite - time.time()))
                if self.buf[1] == 0:
                    total += n
                    if primero is None:
                        primero = time.time() - inicio
                self.buf = self.buf[4 + n:]
            except socket.timeout:
                break
        return total, primero

    def cerrar(self):
        try:
            self.s.close()
        except OSError:
            pass


def iniciar_video(r, auth, uri, h, cuerpo, print=print):
    """SETUP por TCP y PLAY del video que describió el DESCRIBE. Devuelve (base, sesión) o None.
    Con otro `print` los pasos se anotan en vez de mostrarse (varias cámaras a la vez)."""
    base = (h.get("content-base") or [uri])[0].rstrip("/")
    pista = re.search(r"m=video.*?a=control:(\S+)", cuerpo, re.S)
    control = pista.group(1) if pista else "trackID=1"
    url_pista = control if control.startswith("rtsp://") else f"{base}/{control}"

    estado, h2, _ = r.pedir("SETUP", url_pista,
                            {"Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"},
                            auth.cabecera("SETUP", url_pista) if auth.disponible() else None)
    print(f"  SETUP (TCP): {estado}")
    if " 200" not in estado:
        print("  RESULTADO: el DVR no acepta video por TCP en este canal.")
        return None
    sesion = (h2.get("session") or [""])[0].split(";")[0]
    estado, _, _ = r.pedir("PLAY", base, {"Session": sesion, "Range": "npt=0.000-"},
                           auth.cabecera("PLAY", base) if auth.disponible() else None)
    print(f"  PLAY: {estado}")
    if " 200" not in estado:
        print("  RESULTADO: el DVR no inició el video.")
        return None
    return base, sesion


def codigo_describe(host, puerto, usuario, clave, ruta):
    """Código RTSP de DESCRIBE (autenticándose si hace falta), o None si no hubo respuesta."""
    uri = f"rtsp://{host}:{puerto}{ruta}"
    try:
        r = Rtsp(host, puerto)
    except OSError:
        return None
    try:
        estado, h, _ = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"})
        if " 401" in estado:
            a = Autenticacion(usuario, clave)
            a.cargar(h.get("www-authenticate", []))
            if a.disponible():
                estado, _, _ = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"},
                                       a.cabecera("DESCRIBE", uri))
        partes = estado.split()
        return int(partes[1]) if len(partes) > 1 and partes[1].isdigit() else None
    except (OSError, ConnectionError, ValueError):
        return None
    finally:
        r.cerrar()


def probar_todos(host, puerto, usuario, clave, canales):
    """Pide cada canal en calidad liviana (N02) y alta (N01), sin descargar video."""
    print(f"\n== 4. Calidad liviana y alta de cada canal ({len(canales)}) ==")
    print("  Canal  Tipo       Liviana  Alta     Nombre")
    sin_liviana, sin_nada = [], []
    texto = lambda c: "OK" if c == 200 else (f"error {c}" if c else "sin resp.")
    for canal, (nombre, tipo) in canales.items():
        sub = codigo_describe(host, puerto, usuario, clave, f"/Streaming/Channels/{canal * 100 + 2}")
        alta = codigo_describe(host, puerto, usuario, clave, f"/Streaming/Channels/{canal * 100 + 1}")
        print(f"  {canal:>5}  {tipo:<10} {texto(sub):<8} {texto(alta):<8} {nombre}")
        if sub == 401 or alta == 401:
            print("  RESULTADO: usuario o contraseña rechazados por RTSP; se detiene para no bloquear la cuenta.")
            return
        if sub != 200 and alta == 200:
            sin_liviana.append(canal)
        elif sub != 200 and alta != 200:
            sin_nada.append(canal)
    if sin_liviana:
        print(f"\n  Sin calidad liviana: {', '.join(map(str, sin_liviana))}. En la cuadrícula saldrán con error: "
              "revisa su subflujo (H.264, 640x480, 15 fps), desde el NVR si la cámara no guarda el cambio.")
    if sin_nada:
        print(f"\n  Sin video en ninguna calidad: {', '.join(map(str, sin_nada))} "
              "(cámara desconectada o número de canal distinto al de la lista).")
    if not sin_liviana and not sin_nada:
        print("\n  Todos los canales entregan las dos calidades.")


def probar_rtsp(host, puerto, usuario, clave, canal, flujo):
    ruta = f"/Streaming/Channels/{canal * 100 + flujo}"
    uri = f"rtsp://{host}:{puerto}{ruta}"
    nombre_flujo = "principal" if flujo == 1 else "substream"
    print(f"\n== 3. Video RTSP, canal {canal} ({nombre_flujo}) ==")
    try:
        r = Rtsp(host, puerto)
    except OSError as e:
        print(f"  FALLA: no se pudo conectar a {host}:{puerto} ({e.__class__.__name__})")
        return
    try:
        auth = Autenticacion(usuario, clave)
        estado, h, cuerpo = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"})
        print(f"  DESCRIBE sin credenciales: {estado}")
        if " 401" in estado:
            auth.cargar(h.get("www-authenticate", []))
            print(f"  El DVR pide autenticación: {resumen_desafios(h.get('www-authenticate', []))}")
            estado, h, cuerpo = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"},
                                        auth.cabecera("DESCRIBE", uri))
            print(f"  DESCRIBE con usuario y contraseña: {estado}")
        if " 401" in estado:
            print("  RESULTADO: usuario o contraseña rechazados para RTSP. Si en la web sí entras, "
                  "ESTE equipo puede estar bloqueado por intentos fallidos (~30 min).")
            return
        if " 404" in estado:
            antigua = f"rtsp://{host}:{puerto}/h264/ch{canal}/{'main' if flujo == 1 else 'sub'}/av_stream"
            e2, _, _ = r.pedir("DESCRIBE", antigua, {"Accept": "application/sdp"},
                               auth.cabecera("DESCRIBE", antigua) if auth.disponible() else None)
            if " 200" in e2:
                print("  RESULTADO: este DVR usa el formato ANTIGUO de dirección de video "
                      f"(/h264/ch{canal}/...). La app aún no lo soporta: avísame.")
            else:
                print("  RESULTADO: la clave sirve pero ese canal no existe (revisa el número de canal).")
            return
        if " 200" not in estado:
            print("  RESULTADO: respuesta inesperada. Revisa el puerto RTSP.")
            return

        codec = re.search(r"a=rtpmap:\d+\s+([\w\-]+)/90000", cuerpo)
        print(f"  Códec de video: {codec.group(1) if codec else 'desconocido'}"
              "  (H264 = compatible casi siempre; H265 puede fallar en tablets/TV)")

        if iniciar_video(r, auth, uri, h, cuerpo) is None:
            return
        total, primero = r.medir_video(4.0)
        if total > 0:
            print(f"  RESULTADO: OK. Llegaron {total // 1024} KB de video en 4 s "
                  f"(primer dato a los {primero:.1f} s).")
        else:
            print("  RESULTADO: el DVR aceptó todo pero NO envió video en 4 s "
                  "(revisa límite de conexiones simultáneas, códec o permisos de vista en vivo).")
    except socket.timeout:
        print(f"  RESULTADO: el puerto {puerto} no contestó a tiempo. No parece ser el puerto RTSP: "
              "prueba sin --rtsp para que el script lo busque, o revisa el puerto RTSP en iVMS-2000.")
    except (ConnectionError, OSError) as e:
        print(f"  FALLA durante la prueba: {e}")
    finally:
        r.cerrar()


# ------------------------------------------------- varias a la vez y repetido

def ver_canal(host, puerto, usuario, clave, canal, flujo, hasta, detener=None, espera=0.0):
    """Abre el video de un canal como la app y lo lee hasta la hora `hasta`. No imprime nada."""
    res = {"canal": canal, "pasos": [], "kb": 0, "primero": None, "codec": "", "rechazo": False}
    corto = lambda t: t.strip().replace("RTSP/1.0 ", "")
    if espera:
        time.sleep(espera)
    if detener is not None and detener.is_set():
        res["pasos"].append("no se probó")
        return res
    uri = f"rtsp://{host}:{puerto}/Streaming/Channels/{canal * 100 + flujo}"
    try:
        r = Rtsp(host, puerto)
    except OSError as e:
        res["pasos"].append(f"sin conexión al puerto {puerto} ({e.__class__.__name__})")
        return res
    try:
        auth = Autenticacion(usuario, clave)
        estado, h, cuerpo = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"})
        if " 401" in estado:
            auth.cargar(h.get("www-authenticate", []))
            if auth.disponible():
                estado, h, cuerpo = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"},
                                            auth.cabecera("DESCRIBE", uri))
        res["pasos"].append("DESCRIBE " + corto(estado))
        if " 401" in estado:
            # Otro intento con la clave rechazada acerca el bloqueo de esta PC.
            res["rechazo"] = True
            if detener is not None:
                detener.set()
            return res
        if " 200" not in estado:
            return res
        codec = re.search(r"a=rtpmap:\d+\s+([\w\-]+)/90000", cuerpo)
        res["codec"] = codec.group(1) if codec else "?"

        def anotar(texto):
            if not texto.strip().startswith("RESULTADO"):
                res["pasos"].append(corto(texto))

        if iniciar_video(r, auth, uri, h, cuerpo, print=anotar) is None:
            return res
        total, primero = r.medir_video(max(1.0, hasta - time.time()))
        res["kb"], res["primero"] = total // 1024, primero
        if total == 0:
            res["pasos"].append("no llegó video")
    except socket.timeout:
        res["pasos"].append("sin respuesta a tiempo")
    except (ConnectionError, OSError) as e:
        res["pasos"].append(f"conexión cortada ({e or e.__class__.__name__})")
    finally:
        r.cerrar()
    return res


def fila(res):
    primero = f"{res['primero']:.1f} s" if res["primero"] is not None else "-"
    return (f"{res['canal']:>5}  {'OK' if res['kb'] else 'FALLA':<6} {res['kb']:>6} KB  {primero:>7}  "
            f"{res['codec']:<5} {' · '.join(res['pasos'])}")


AVISO_RECHAZO = ("  RESULTADO: usuario o contraseña rechazados por RTSP; se detiene para no bloquear "
                 "esta PC en el DVR.")


def probar_simultaneas(host, puerto, usuario, clave, canales, flujo, segundos=8.0, paso=0.35, contar=None):
    """Abre varios canales a la vez y los deja abiertos, como una página de la cuadrícula.
    `contar` se llama con todo abierto: dice si el DVR cuenta bien sus videos abiertos."""
    calidad = "calidad alta" if flujo == 1 else "calidad liviana"
    print(f"\n== 6. {len(canales)} cámaras a la vez, como una página de la TV ({calidad}) ==")
    print(f"  Se abren de una en una cada {paso} s y quedan abiertas unos {segundos:.0f} s.")
    detener = threading.Event()
    hasta = time.time() + paso * len(canales) + segundos
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(canales)) as ex:
        futuros = [ex.submit(ver_canal, host, puerto, usuario, clave, c, flujo, hasta, detener, i * paso)
                   for i, c in enumerate(canales)]
        if contar is not None:
            time.sleep(paso * len(canales) + 2)
            if contar() == 0:
                print("    (marca 0 con videos abiertos: este equipo no cuenta los de RTSP, ese dato no sirve)")
        resultados = [f.result() for f in futuros]
    print("  Canal  Estado   Video    1er dato  Códec Pasos")
    for res in resultados:
        print("  " + fila(res))
    if any(r["rechazo"] for r in resultados):
        print(AVISO_RECHAZO)
        return
    fallan = [r["canal"] for r in resultados if not r["kb"]]
    if not fallan:
        print(f"\n  RESULTADO: OK. Las {len(canales)} entregaron video a la vez desde esta PC.")
        return
    print(f"\n  Solo {len(canales) - len(fallan)} de {len(canales)} entregaron video. "
          f"Se prueban solas las que fallaron ({', '.join(map(str, fallan))}):")
    time.sleep(2)  # da tiempo a que el DVR suelte las conexiones anteriores
    solas_bien = []
    for canal in fallan:
        res = ver_canal(host, puerto, usuario, clave, canal, flujo, time.time() + 4)
        print("  " + fila(res))
        if res["rechazo"]:
            print(AVISO_RECHAZO)
            return
        if res["kb"]:
            solas_bien.append(canal)
    if len(solas_bien) == len(fallan):
        print("\n  RESULTADO: solas sí funcionan. El DVR no sostiene tantos videos a la vez "
              "(límite de conexiones o de ancho de banda, contando lo que ya tienen abierto las TV e iVMS).")
    elif not solas_bien:
        print("\n  RESULTADO: también fallan solas. El problema es de esos canales, no de la cantidad.")
    else:
        resto = [c for c in fallan if c not in solas_bien]
        print(f"\n  RESULTADO: mezcla. Solas funcionan {', '.join(map(str, solas_bien))} (límite del DVR) "
              f"y siguen fallando {', '.join(map(str, resto))} (problema del canal).")


def probar_repetido(host, puerto, usuario, clave, canal, flujo, veces, pausa=15):
    """Pide el mismo canal varias veces, para fallas que aparecen solo a ratos."""
    print(f"\n== 7. Canal {canal} pedido {veces} veces, una cada {pausa} s (Ctrl+C para cortar) ==")
    print("  Hora      Canal  Estado   Video    1er dato  Códec Pasos")
    hechas = fallas = 0
    try:
        for i in range(veces):
            if i:
                time.sleep(pausa)
            res = ver_canal(host, puerto, usuario, clave, canal, flujo, time.time() + 3)
            hechas += 1
            fallas += 0 if res["kb"] else 1
            print(f"  {datetime.datetime.now():%H:%M:%S}  " + fila(res))
            if res["rechazo"]:
                print(AVISO_RECHAZO)
                break
    except KeyboardInterrupt:
        print("  (cortado)")
    print(f"\n  RESULTADO: {fallas} de {hechas} intentos fallaron.")


class Doble:
    """Escribe en la pantalla y en el archivo de registro a la vez."""

    def __init__(self, *salidas):
        self.salidas = salidas

    def write(self, texto):
        for s in self.salidas:
            s.write(texto)
        return len(texto)

    def flush(self):
        for s in self.salidas:
            s.flush()


# ------------------------------------------------------------ grabaciones
# Lo que usará la app para ver grabaciones: buscar los tramos grabados por ISAPI
# y reproducirlos por RTSP (/Streaming/tracks/<canal>01?starttime=...).

FECHA_HORA = re.compile(r"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.\d+)?(Z|[+-]\d\d:?\d\d)?")
TIPOS_GRABACION = {"timing": "continua", "motion": "movimiento", "vmd": "movimiento",
                   "alarm": "alarma", "manual": "manual", "allevent": "evento"}
UN_DIA = datetime.timedelta(days=1)


def leer_fecha(texto):
    """'2026-09-30T08:00:00Z' -> (datetime sin zona, sufijo: 'Z', '-05:00' o ''); (None, '') si no es fecha."""
    m = FECHA_HORA.search(texto or "")
    if not m:
        return None, ""
    return datetime.datetime(*map(int, m.groups()[:6])), m.group(7) or ""


def a_desfase(sufijo):
    """'-05:00' -> timedelta de -5 h; None si no es un desfase."""
    m = re.fullmatch(r"([+-])(\d\d):?(\d\d)", sufijo or "")
    if not m:
        return None
    t = datetime.timedelta(hours=int(m.group(2)), minutes=int(m.group(3)))
    return -t if m.group(1) == "-" else t


def rangos(numeros):
    """[0, 1, 2, 5] -> '0-2, 5'."""
    partes, inicio, previo = [], None, None
    for n in sorted(numeros):
        if inicio is not None and n == previo + 1:
            previo = n
            continue
        if inicio is not None:
            partes.append(f"{inicio}-{previo}" if previo > inicio else str(inicio))
        inicio = previo = n
    if inicio is not None:
        partes.append(f"{inicio}-{previo}" if previo > inicio else str(inicio))
    return ", ".join(partes)


def hora_dvr(host, puerto_http, usuario, clave):
    """Muestra la hora del DVR y la compara con la de la PC. Devuelve (hora local del DVR, sufijo)."""
    try:
        xml = consultar(host, puerto_http, usuario, clave, "/ISAPI/System/time", False)
    except Grave:
        raise
    except RuntimeError as e:
        print(f"  Hora del DVR: no se pudo leer ({e or 'no disponible'})")
        return None, ""
    local, sufijo = leer_fecha(etiqueta(xml, "localTime"))
    if local is None:
        print("  Hora del DVR: no se pudo leer")
        return None, ""
    zona = f" (UTC{sufijo})" if a_desfase(sufijo) is not None else ""
    dif = (local - datetime.datetime.now()).total_seconds()
    print(f"  Hora del DVR: {local:%Y-%m-%d %H:%M:%S}{zona}, modo {etiqueta(xml, 'timeMode') or '?'}. "
          f"Diferencia con esta PC: {dif:+.0f} s")
    if abs(dif) > 120:
        print("  AVISO: el reloj del DVR no coincide con el de la PC. La app usará la hora del DVR.")
    return local, sufijo


def dias_con_grabacion(host, puerto_http, usuario, clave, pista, dia):
    """Días del mes con algo grabado en la pista (consulta que no todos los DVR tienen)."""
    datos = ('<?xml version="1.0" encoding="UTF-8"?><trackDailyParam>'
             f"<year>{dia.year}</year><monthOfYear>{dia.month}</monthOfYear></trackDailyParam>")
    xml = consultar(host, puerto_http, usuario, clave,
                    f"/ISAPI/ContentMgmt/record/tracks/{pista}/dailyDistribution", False, datos)
    dias = []
    for d in re.findall(r"<day>(.*?)</day>", xml, re.S):
        n = etiqueta(d, "dayOfMonth")
        if n.isdigit() and etiqueta(d, "record").lower() == "true":
            dias.append(int(n))
    return dias


def buscar_tramos(host, puerto_http, usuario, clave, pista, dia, sufijo):
    """Todos los tramos grabados de una pista en un día. Devuelve (tramos, último estado del DVR)."""
    id_busqueda = str(uuid.uuid4()).upper()
    tramos, posicion, estado = [], 0, ""
    for _ in range(40):  # tope: 40 páginas de 50 resultados
        datos = ('<?xml version="1.0" encoding="UTF-8"?><CMSearchDescription>'
                 f"<searchID>{id_busqueda}</searchID>"
                 f"<trackList><trackID>{pista}</trackID></trackList>"
                 f"<timeSpanList><timeSpan><startTime>{dia:%Y-%m-%d}T00:00:00{sufijo}</startTime>"
                 f"<endTime>{dia:%Y-%m-%d}T23:59:59{sufijo}</endTime></timeSpan></timeSpanList>"
                 "<maxResults>50</maxResults>"
                 # "Postion" así, con el error de Hikvision.
                 f"<searchResultPostion>{posicion}</searchResultPostion>"
                 "<metadataList><metadataDescriptor>//recordType.meta.std-cgi.com</metadataDescriptor>"
                 "</metadataList></CMSearchDescription>")
        xml = consultar(host, puerto_http, usuario, clave, "/ISAPI/ContentMgmt/search", False, datos, 20)
        estado = etiqueta(xml, "responseStatusStrg").upper()
        items = re.findall(r"<searchMatchItem>(.*?)</searchMatchItem>", xml, re.S)
        for it in items:
            ini, suf = leer_fecha(etiqueta(it, "startTime"))
            fin, _ = leer_fecha(etiqueta(it, "endTime"))
            if ini and fin:
                tramos.append({
                    "ini": ini, "fin": fin, "sufijo": suf,
                    "tipo": etiqueta(it, "metadataDescriptor").rstrip("/").rsplit("/", 1)[-1],
                    "codec": etiqueta(it, "codecType"),
                    "uri": etiqueta(it, "playbackURI").replace("&amp;", "&"),
                })
        posicion += len(items)
        if estado != "MORE" or not items:
            break
    return sorted(tramos, key=lambda t: t["ini"]), estado


def mostrar_tramos(tramos, dia, formato):
    inicio_dia = datetime.datetime.combine(dia, datetime.time())
    hora = lambda t: f"{t:%H:%M:%S}" if t.date() == dia else f"{t:%d/%m %H:%M:%S}"

    # Tramos seguidos (con menos de 5 s entre uno y otro) se muestran como uno.
    bloques = []
    for t in tramos:
        if bloques and t["ini"] <= bloques[-1][1] + datetime.timedelta(seconds=5):
            bloques[-1][1] = max(bloques[-1][1], t["fin"])
        else:
            bloques.append([t["ini"], t["fin"]])
    horas = set()
    for ini, fin in bloques:
        h = max(ini, inicio_dia).replace(minute=0, second=0)
        while h < min(fin, inicio_dia + UN_DIA):
            horas.add(h.hour)
            h += datetime.timedelta(hours=1)

    tipos = collections.Counter(TIPOS_GRABACION.get(t["tipo"].lower(), t["tipo"] or "?") for t in tramos)
    print(f"  {len(tramos)} tramos. Tipos: {', '.join(f'{k} ({v})' for k, v in tipos.items())}. "
          f"Hora de la búsqueda: {'termina en Z' if formato == 'Z' else 'con desfase ' + formato}")
    codecs = sorted({t["codec"] for t in tramos if t["codec"]})
    if codecs:
        print(f"  Códec según el DVR: {', '.join(codecs)}")
    print(f"  Horas con grabación: {rangos(horas)}")
    print("  Grabado (tramos seguidos unidos):")
    for ini, fin in bloques[:30]:
        print(f"    {hora(ini)} a {hora(fin)}  ({(fin - ini).total_seconds() / 60:.0f} min)")
    if len(bloques) > 30:
        print(f"    ... y {len(bloques) - 30} más")
    if tramos[0]["uri"]:
        # Sin la IP: solo la ruta, para ver el formato que usa el DVR.
        print(f"  Ruta que da el DVR: {re.sub(r'^rtsp://[^/]*', '', tramos[0]['uri'])[:140]}")


def deducir_zona(tramos, ahora_dvr, sufijo_dvr):
    """Con lo grabado hoy: si lo último termina cerca de la hora del DVR, las horas son
    la hora local del DVR; si coincide restando el desfase, son UTC."""
    ultimo = max(t["fin"] for t in tramos)
    margen = datetime.timedelta(minutes=20)
    if abs(ahora_dvr - ultimo) <= margen:
        print(f"  Zona horaria: lo último grabado termina a las {ultimo:%H:%M:%S} y el DVR marca las "
              f"{ahora_dvr:%H:%M:%S}. Las horas son la hora LOCAL del DVR (aunque terminen en Z).")
        return
    desfase = a_desfase(sufijo_dvr)
    if desfase is not None and abs(ahora_dvr - desfase - ultimo) <= margen:
        print(f"  Zona horaria: lo último grabado termina a las {ultimo:%H:%M:%S}, que es la hora del DVR "
              "en UTC. Las horas de la búsqueda son UTC: la app tendrá que convertirlas.")
        return
    print(f"  Zona horaria: lo último grabado termina a las {ultimo:%H:%M:%S} y el DVR marca las "
          f"{ahora_dvr:%H:%M:%S}. No se puede deducir (¿graba solo con movimiento?): confírmalo con --vlc.")


def describir(r, auth, uri, informar=False):
    """DESCRIBE, autenticándose con el desafío del DVR si hace falta."""
    cab = auth.cabecera("DESCRIBE", uri) if auth.disponible() else None
    estado, h, cuerpo = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"}, cab)
    if informar and " 401" in estado:
        print("    sin credenciales: 401, el DVR entendió el pedido y pide la contraseña")
    if " 401" in estado and cab is None:
        auth.cargar(h.get("www-authenticate", []))
        if auth.disponible():
            estado, h, cuerpo = r.pedir("DESCRIBE", uri, {"Accept": "application/sdp"},
                                        auth.cabecera("DESCRIBE", uri))
    return estado, h, cuerpo


def abrir_grabacion(host, puerto, usuario, clave, rutas):
    """Prueba las rutas en orden, cada una en una conexión nueva (tras un tiempo de espera
    agotado la conexión queda inservible). Devuelve (r, auth, uri, h, sdp) o None."""
    for texto, ruta in rutas:
        uri = f"rtsp://{host}:{puerto}{ruta}"
        try:
            r = Rtsp(host, puerto, espera=15)  # buscar en el disco puede tardar
        except OSError as e:
            print(f"  FALLA: no se pudo conectar a {host}:{puerto} ({e.__class__.__name__})")
            return None
        auth = Autenticacion(usuario, clave)
        t = time.time()
        try:
            print(f"  DESCRIBE {texto}: {ruta.split('?')[0]}?...")
            estado, h, cuerpo = describir(r, auth, uri, informar=True)
        except socket.timeout:
            print(f"    sin respuesta en 15 s ({time.time() - t:.0f} s)")
            r.cerrar()
            print("  RESULTADO: el DVR no contestó. No se prueban otras rutas para no cargarlo más. "
                  "Revisa que el video en vivo de este DVR siga funcionando; si no, reinícialo.")
            return None
        except (ConnectionError, OSError) as e:
            print(f"    el DVR cortó la conexión ({e})")
            r.cerrar()
            continue
        print(f"    resultado: {estado}   ({time.time() - t:.1f} s)")
        if " 200" in estado:
            return r, auth, uri, h, cuerpo
        r.cerrar()
        if " 401" in estado:
            print("  RESULTADO: usuario o contraseña rechazados para RTSP.")
            return None
    print("  RESULTADO: el DVR no entregó la grabación con ninguna ruta "
          "(revisa la hora o el permiso de reproducción).")
    return None


def probar_video_grabacion(host, puerto, usuario, clave, pista, desde, ruta_dvr=""):
    """Pide la grabación por RTSP desde una hora, mide el video y prueba pausar y reanudar.
    ruta_dvr es la playbackURI que dio la búsqueda (sin IP), como otra forma de pedirla.
    Devuelve la ruta que funcionó (para --vlc), o None."""
    print(f"\n  -- Video de la grabación desde las {desde:%H:%M:%S} (pista {pista}) --")
    inicio = f"{desde:%Y%m%dT%H%M%S}Z"
    # Primero la forma de la playbackURI del DVR (barra antes del ?): un DVR híbrido
    # se colgó con la forma sin barra, que el NVR sí aceptaba.
    rutas = [("con barra antes del ?", f"/Streaming/tracks/{pista}/?starttime={inicio}"),
             ("sin barra", f"/Streaming/tracks/{pista}?starttime={inicio}")]
    if ruta_dvr:
        rutas.append(("con la ruta que dio el DVR",
                      re.sub(r"starttime=[0-9TZ]+", f"starttime={inicio}", ruta_dvr)))
    rutas.append(("con starttime y endtime",
                  f"/Streaming/tracks/{pista}?starttime={inicio}&endtime={desde:%Y%m%d}T235959Z"))
    es_rtsp, _ = clasificar(host, puerto)
    if not es_rtsp:
        print(f"  FALLA: el puerto {puerto} no contesta RTSP ahora mismo (el DVR puede estar colgado). "
              "No se pide la grabación.")
        return None
    abierto = abrir_grabacion(host, puerto, usuario, clave, rutas)
    if abierto is None:
        return None
    r, auth, uri, h, cuerpo = abierto
    ruta = re.sub(r"^rtsp://[^/]*", "", uri)
    try:
        codec = re.search(r"a=rtpmap:\d+\s+([\w\-]+)/90000", cuerpo)
        rango = re.search(r"a=range:(\S+)", cuerpo)
        print(f"  Códec de video: {codec.group(1) if codec else 'desconocido'}"
              + (f"   Rango que anuncia: {rango.group(1)}" if rango else ""))
        iniciado = iniciar_video(r, auth, uri, h, cuerpo)
        if iniciado is None:
            return None
        base, sesion = iniciado
        total, primero = r.medir_video(4.0)
        if not total:
            print("  RESULTADO: el DVR aceptó pero NO envió video en 4 s (sin grabación a esa hora, "
                  "o el DVR llegó a su límite de reproducciones al mismo tiempo).")
            return None
        print(f"  Video: OK. Llegaron {total // 1024} KB en 4 s (primer dato a los {primero:.1f} s).")

        # Pausa y reanudar, como hará la app con el botón OK.
        cab = lambda m: auth.cabecera(m, base) if auth.disponible() else None
        e_pausa, _, _ = r.pedir("PAUSE", base, {"Session": sesion}, cab("PAUSE"))
        en_pausa, _ = r.medir_video(3.0)
        e_play, _, _ = r.pedir("PLAY", base, {"Session": sesion}, cab("PLAY"))
        despues, _ = r.medir_video(3.0)
        print(f"  PAUSE: {e_pausa}   (en 3 s de pausa llegaron {en_pausa // 1024} KB)")
        print(f"  PLAY para seguir: {e_play}   (en 3 s llegaron {despues // 1024} KB)")
        if " 200" in e_pausa and " 200" in e_play and despues > 0 and en_pausa * 3 < despues:
            print("  RESULTADO: OK. La grabación se ve y la pausa funciona.")
        else:
            print("  RESULTADO: la grabación se ve, pero la pausa no funciona bien. La app pausará "
                  "cerrando el video y abriéndolo de nuevo desde la misma hora.")
        return ruta
    except socket.timeout:
        print(f"  FALLA: el puerto {puerto} dejó de contestar.")
    except (ConnectionError, OSError) as e:
        print(f"  FALLA durante la prueba: {e}")
    finally:
        r.cerrar()


def probar_grabaciones(host, puerto_http, rtsp, usuario, clave, canal, dia, hora):
    """Sección 5. Devuelve (hora, ruta RTSP) de la grabación que se vio, para --vlc; o None."""
    pista = canal * 100 + 1
    print(f"\n== 5. Grabaciones del canal {canal} (pista {pista}) ==")
    try:
        ahora_dvr, sufijo_dvr = hora_dvr(host, puerto_http, usuario, clave)
        if dia is None:
            dia = (ahora_dvr or datetime.datetime.now()).date()
        print(f"  Día: {dia:%Y-%m-%d}")

        try:
            dias = dias_con_grabacion(host, puerto_http, usuario, clave, pista, dia)
            print(f"  Días de {dia:%m/%Y} con grabación: {rangos(dias) or 'ninguno'}")
        except Grave:
            raise
        except No404:
            print("  Días con grabación del mes: el DVR no tiene esa consulta (la app mostrará todos los días).")
        except RuntimeError as e:
            print(f"  Días con grabación del mes: {e}")

        try:
            formato = "Z"
            tramos, estado = buscar_tramos(host, puerto_http, usuario, clave, pista, dia, formato)
            if not tramos and a_desfase(sufijo_dvr) is not None:
                # Algunos firmwares quieren la hora con su desfase en vez de Z.
                otros, estado2 = buscar_tramos(host, puerto_http, usuario, clave, pista, dia, sufijo_dvr)
                if otros:
                    tramos, estado, formato = otros, estado2, sufijo_dvr
        except Grave:
            raise
        except No404:
            print("  FALLA: el DVR no tiene la búsqueda de grabaciones (/ISAPI/ContentMgmt/search).")
            return None
        except RuntimeError as e:
            texto = str(e)
            if "permiso" in texto:
                texto += " (necesita el permiso de Reproducción en el DVR)"
            print(f"  FALLA en la búsqueda: {texto}")
            return None
        if not tramos:
            print(f"  No hay grabaciones de este canal ese día (el DVR respondió: {estado or 'sin estado'}).")
            return None
        mostrar_tramos(tramos, dia, formato)
        if ahora_dvr is not None and dia == ahora_dvr.date():
            deducir_zona(tramos, ahora_dvr, sufijo_dvr)

        try:
            livianos, _ = buscar_tramos(host, puerto_http, usuario, clave, pista + 1, dia, formato)
            print(f"  Pista liviana ({pista + 1}): " + (
                f"{len(livianos)} tramos. El DVR también graba la calidad liviana."
                if livianos else "sin grabaciones. El DVR solo graba la calidad alta."))
        except Grave:
            raise
        except RuntimeError as e:
            # Si la pista no existe, algunos DVR responden 400 badXmlContent en vez de "sin resultados".
            no_existe = isinstance(e, No404) or "badXmlContent" in str(e)
            print(f"  Pista liviana ({pista + 1}): " + (
                "el DVR no la tiene. Solo graba la calidad alta." if no_existe
                else f"no se pudo consultar ({e})."))

        if hora is not None:
            desde = datetime.datetime.combine(dia, hora)
            if not any(t["ini"] <= desde < t["fin"] for t in tramos):
                print(f"  AVISO: no hay grabación a las {hora:%H:%M}; se prueba igual.")
        else:
            # 30 s después del inicio del primer tramo: justo en el borde algunos DVR fallan.
            t = tramos[0]
            desde = max(t["ini"], datetime.datetime.combine(dia, datetime.time()))
            desde = min(desde + datetime.timedelta(seconds=30), t["fin"])
        if rtsp is None:
            print("  Sin puerto RTSP: no se prueba el video.")
            return None
        tramo = next((t for t in tramos if t["ini"] <= desde < t["fin"]), tramos[0])
        ruta_dvr = re.sub(r"^rtsp://[^/]*", "", tramo["uri"])
        ruta = probar_video_grabacion(host, rtsp, usuario, clave, pista, desde, ruta_dvr)
        return (desde, ruta) if ruta else None
    except Grave as e:
        print(f"  FALLA: {e}")
        return None


# ------------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description="Diagnóstico rápido de un DVR Hikvision")
    ap.add_argument("host")
    ap.add_argument("-u", "--usuario")
    ap.add_argument("--canal", type=int, default=1)
    ap.add_argument("--rtsp", type=int, help="fuerza el puerto RTSP en vez de buscarlo")
    ap.add_argument("--http", type=int, default=80, help="puerto web del DVR (por defecto 80)")
    ap.add_argument("--puertos", help="puertos extra a probar, separados por coma")
    ap.add_argument("--escanear", action="store_true",
                    help="busca el puerto RTSP entre TODOS los puertos (1-65535)")
    ap.add_argument("--principal", action="store_true", help="prueba calidad principal en vez de substream")
    ap.add_argument("--vlc", action="store_true", help="abre VLC con el video (usa la contraseña ingresada)")
    ap.add_argument("--todos", action="store_true",
                    help="revisa la calidad liviana y alta de TODOS los canales del DVR")
    ap.add_argument("--simultaneas", type=int, nargs="?", const=9, metavar="N",
                    help="abre N cámaras a la vez (por defecto 9), como una página de la TV")
    ap.add_argument("--repetir", type=int, metavar="N",
                    help="pide el video del canal (--canal) N veces, una cada 15 s")
    ap.add_argument("--registro", nargs="?", const="", metavar="ARCHIVO",
                    help="guarda lo que sale en pantalla en un archivo .log (sin la contraseña)")
    ap.add_argument("--grabaciones", action="store_true",
                    help="busca lo grabado del canal (--canal) y prueba el video de la grabación")
    ap.add_argument("--dia", help="día de las grabaciones, AAAA-MM-DD (por defecto hoy, según el DVR)")
    ap.add_argument("--hora", help="hora desde la que se prueba la grabación, HH:MM (por defecto el primer tramo)")
    a = ap.parse_args()

    try:
        if not ipaddress.ip_address(a.host).is_private:
            raise ValueError
    except ValueError:
        sys.exit("La IP debe ser de red local (10.x, 172.16-31.x, 192.168.x).")
    try:
        dia = datetime.date.fromisoformat(a.dia) if a.dia else None
    except ValueError:
        sys.exit("--dia debe ser AAAA-MM-DD, por ejemplo 2026-09-29.")
    try:
        hora = datetime.datetime.strptime(a.hora, "%H:%M").time() if a.hora else None
    except ValueError:
        sys.exit("--hora debe ser HH:MM, por ejemplo 14:30.")
    if (a.dia or a.hora) and not a.grabaciones:
        sys.exit("--dia y --hora solo sirven con --grabaciones.")
    if a.simultaneas is not None and not 2 <= a.simultaneas <= 32:
        sys.exit("--simultaneas debe estar entre 2 y 32.")
    if a.repetir is not None and not 2 <= a.repetir <= 500:
        sys.exit("--repetir debe estar entre 2 y 500.")

    ahora = datetime.datetime.now()
    if a.registro is not None:
        ruta = os.path.abspath(a.registro or f"registro_dvr_{a.host}_{ahora:%Y%m%d-%H%M%S}.log")
        archivo = open(ruta, "w", encoding="utf-8")
        pantalla = sys.stdout
        sys.stdout = Doble(pantalla, archivo)

        def cerrar_registro():
            sys.stdout = pantalla
            archivo.close()
            print(f"\nRegistro guardado en {ruta} (no contiene la contraseña).")

        atexit.register(cerrar_registro)
    print(f"Prueba del {ahora:%Y-%m-%d %H:%M:%S} a {a.host}, desde la PC {ip_de_esta_pc(a.host)}\n")

    identificar(a.host, a.http)
    print()

    extra = [int(p) for p in a.puertos.split(",")] if a.puertos else []
    puertos = list(dict.fromkeys(([a.rtsp] if a.rtsp else []) + extra + PUERTOS_COMUNES))
    if a.rtsp:
        rtsp = a.rtsp
    elif a.escanear:
        rtsp = escanear(a.host)
    else:
        rtsp = buscar_puerto_rtsp(a.host, puertos)
    if a.rtsp:
        print(f"== 1. Puerto RTSP forzado: {a.rtsp} ==")
        opciones = f"OPTIONS rtsp://{a.host}:{a.rtsp}/ RTSP/1.0\r\nCSeq: 1\r\n\r\n"
        r = hablar(a.host, a.rtsp, opciones.encode())
        if r is None:
            print(f"  AVISO: el puerto {a.rtsp} está cerrado.")
        elif not r.startswith(b"RTSP/"):
            print(f"  AVISO: el puerto {a.rtsp} responde, pero NO habla RTSP. Prueba sin --rtsp para buscarlo.")
        else:
            print(f"  El puerto {a.rtsp} habla RTSP.")

    if rtsp is None and a.escanear:
        print("\nNingún puerto del equipo habla RTSP: este DVR no ofrece video por RTSP "
              "(solo por su puerto de servidor/SDK, el que usa iVMS).")
    elif rtsp is None:
        print("\nNingún puerto probado habló RTSP. Búscalo en todos los puertos con --escanear, "
              "o revísalo en iVMS: Configuración remota > Red > Puerto > 'Puerto RTSP'.")
    else:
        print(f"\n>> Usa \"puerto\": {rtsp} en la configuración de la app.")

    if not a.usuario:
        print(f"\nAgrega el usuario para probar la contraseña:  python tool/probar_dvr.py {a.host} -u <usuario>")
        return

    clave = getpass.getpass(f"\nContraseña de {a.usuario} (no se muestra): ")
    canales = probar_web(a.host, a.http, a.usuario, clave)
    flujo = 1 if a.principal else 2
    if canales is not None:
        estado_dvr(a.host, a.http, a.usuario, clave)
    if rtsp is not None:
        probar_rtsp(a.host, rtsp, a.usuario, clave, a.canal, flujo)
    if a.todos and rtsp is not None:
        if canales:
            probar_todos(a.host, rtsp, a.usuario, clave, canales)
        else:
            print("\n--todos necesita la lista de canales del DVR (acceso web correcto).")
    # Con el acceso web rechazado no se insiste por RTSP: cada intento acerca el bloqueo.
    if (a.simultaneas or a.repetir) and (rtsp is None or canales is None):
        print("\n--simultaneas y --repetir necesitan el puerto RTSP y el acceso web correcto.")
    else:
        if a.simultaneas:
            lista = list(canales)[:a.simultaneas] or list(range(1, a.simultaneas + 1))
            probar_simultaneas(a.host, rtsp, a.usuario, clave, lista, flujo,
                               contar=lambda: videos_abiertos(a.host, a.http, a.usuario, clave,
                                                              "Videos abiertos según el DVR, durante la prueba"))
        if a.repetir:
            probar_repetido(a.host, rtsp, a.usuario, clave, a.canal, flujo, a.repetir)
    grabacion = None
    if a.grabaciones:
        if canales is None:
            print("\n--grabaciones necesita el acceso web correcto.")
        else:
            grabacion = probar_grabaciones(a.host, a.http, rtsp, a.usuario, clave, a.canal, dia, hora)

    if a.vlc and rtsp is not None and not (a.grabaciones and grabacion is None):
        from urllib.parse import quote
        if a.grabaciones:
            desde, ruta = grabacion
        else:
            ruta = f"/Streaming/Channels/{a.canal * 100 + (1 if a.principal else 2)}"
        url = f"rtsp://{quote(a.usuario, safe='')}:{quote(clave, safe='')}@{a.host}:{rtsp}{ruta}"
        vlc = r"C:\Program Files\VideoLAN\VLC\vlc.exe"
        subprocess.Popen([vlc, "--rtsp-tcp", url])
        print("\nAbriendo VLC...")
        if a.grabaciones:
            print(f"  Compara la hora que se ve en el video con las {desde:%H:%M:%S}: si coincide, "
                  "la hora de las grabaciones es la hora local del DVR.")

    if rtsp is not None and canales is not None:
        print("\n== Configuración sugerida para la app (pon tu contraseña en la página web) ==")
        print(f'  "host": "{a.host}", "puerto": {rtsp}, "puertoHttp": {a.http}, '
              f'"usuario": "{a.usuario}", "canales": ""')


if __name__ == "__main__":
    main()
