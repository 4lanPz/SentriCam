# Cambios

Todas las versiones de SentriCam. Los APK de cada versión están en [Releases](https://github.com/4lanPz/SentriCam/releases).

[English below](#changelog-english)

## [1.3.0] - 2026-12-28

### Corregido
- Reconexión tras un corte de luz o de red: si el DVR se apagaba de golpe, la cámara quedaba con la imagen congelada y no volvía a conectarse sola. Ahora la app lo detecta en unos 10 a 20 segundos y reconecta.
- Un video que llega con fallas (red lenta o con pérdidas) ya no reinicia la conexión de inmediato: se espera a la siguiente imagen sana.

### Mejorado
- Las cámaras aparecen un poco más rápido al cambiar de página.
- Los reproductores se reutilizan al cambiar de página, en lugar de crearse de nuevo cada vez.
- Los reintentos se van espaciando (4, 8, 15 y 30 segundos) para no insistir de más cuando una cámara no responde.
- Mensajes de error más claros: avisan cuando la TV no llega al DVR o cuando el video llega dañado, ya no culpan a la contraseña o al puerto cuando el motivo es otro y muestran la respuesta del DVR.

### Agregado
- Campo **Puerto web** en la página de configuración, para DVR cuya web no está en el puerto 80. Antes solo se podía cambiar importando el JSON.
- **Diagnóstico** en la página de configuración: botón para descargar el registro de la TV (conexiones, errores de cada cámara, estado del equipo) como `.txt`. No incluye usuarios ni contraseñas, pero sí IPs y nombres de cámaras.
- `tool/probar_dvr.py`:
  - muestra el modelo del DVR, hace cuánto está encendido y cuántos videos tiene abiertos;
  - `--simultaneas N`: abre N cámaras a la vez, como una página de la TV, y dice si el DVR las sostiene;
  - `--repetir N`: pide el mismo canal varias veces, para fallas que van y vienen;
  - `--grabaciones`: revisa si el DVR permite reproducir sus grabaciones;
  - `--registro`: guarda el resultado en un archivo `.log`, sin la contraseña.

## [1.1.0] - 2026-09-30

### Corregido
- DVR híbridos (analógicas + cámaras IP): ahora aparecen también las cámaras IP. Antes solo se tomaban las analógicas y las IP había que escribirlas a mano.
  - Un DVR ya guardado conserva sus canales: agrega el número de la cámara IP en **Canales** (por ejemplo `1-16, 17`) o deja el campo vacío y vuelve a guardar.

### Agregado
- Marca **Genérico (RTSP)** como extra para equipos de otras marcas: se escribe la ruta de video y los canales.
- `tool/probar_dvr.py --todos`: revisa la calidad liviana y alta de todos los canales y dice cuáles fallan.

## [1.0.1] - 2026-09-30

Versión de correcciones. Se instala encima de la 1.0.0 sin perder la configuración.

### Estabilidad
- Las cámaras de una página ya no se abren todas a la vez: se abren de una en una, repartidas en unos 3 segundos. Evita que algunas TV se cuelguen o se reinicien al cambiar de página o al ampliar una cámara.
- Al ampliar una cámara (y al volver a la cuadrícula) la app espera a que los videos anteriores se cierren antes de abrir el siguiente.
- Nuevas opciones en **Pantalla**:
  - **Pantalla completa en calidad alta**: si se desactiva, la pantalla completa usa la calidad liviana.
  - **Decodificación por hardware**: si se desactiva, el video se decodifica por software. Para TV que se cuelgan o se reinician.

### Control remoto
- Al cambiar de página con las flechas de la barra superior, el cursor se queda en la flecha para seguir cambiando (antes saltaba a la primera cámara). El cambio automático de página tampoco mueve el cursor de la barra.
- Lo que está seleccionado se resalta en ámbar (botones con fondo ámbar), para verlo de lejos.

### Configuración desde el navegador
- Formulario de DVR más compacto: cada campo ocupa el ancho que necesita (IP, puerto, usuario, contraseña) y en el celular ocupa menos filas.
- Resultado de **Probar** más claro: si todo está bien solo se muestra "✓ funciona · N cámaras"; si algo falla se muestran solo los errores. Los mensajes se borran al editar el DVR, al guardarlo o con la ✕.
- Mensajes de la prueba de conexión más cortos (también en "Administrar DVRs" de la TV).

## [1.0.0] - 2026-09-25

Primera versión pública.

- Cuadrícula de cámaras por páginas (1, 4, 6, 9 o 16), con cambio automático de página opcional.
- Varios DVR a la vez, con los nombres de las cámaras tomados del propio DVR.
- Grupos de cámaras de distintos DVR y selector de qué ver: todo, un grupo o un DVR.
- Pantalla completa en calidad principal.
- Configuración desde el navegador de otro equipo en la misma red, con prueba de conexión por DVR.
- PIN opcional.

---

## Changelog (English)

## [1.3.0] - 2026-12-28

### Fixed
- Reconnection after a power or network cut: if the DVR went down abruptly, the camera stayed on a frozen image and never reconnected by itself. The app now detects it within about 10 to 20 seconds and reconnects.
- Video that arrives with errors (slow or lossy network) no longer restarts the connection right away: the app waits for the next good picture.

### Improved
- Cameras show up a bit faster when changing pages.
- Players are reused when changing pages instead of being created again each time.
- Retries are spaced out (4, 8, 15 and 30 seconds) so an unresponsive camera isn't hammered.
- Clearer error messages: they tell you when the TV can't reach the DVR or the video arrives damaged, no longer blame the password or the port when the cause is something else, and show the DVR's reply.

### Added
- **Puerto web** (web port) field on the setup page, for DVRs whose web service isn't on port 80. Before, it could only be changed by importing the JSON.
- **Diagnóstico** (Diagnostics) on the setup page: a button to download the TV's log (connections, per-camera errors, device status) as a `.txt` file. It never includes usernames or passwords, but it does include IPs and camera names.
- `tool/probar_dvr.py`:
  - shows the DVR model, how long it has been running and how many video streams it has open;
  - `--simultaneas N`: opens N cameras at once, like one page on the TV, and reports whether the DVR can hold them;
  - `--repetir N`: requests the same channel several times, for failures that come and go;
  - `--grabaciones`: checks whether the DVR allows playing back its recordings;
  - `--registro`: saves the output to a `.log` file, without the password.

## [1.1.0] - 2026-09-30

### Fixed
- Hybrid DVRs (analog + IP cameras): IP cameras now show up too. Before, only the analog channels were read and IP cameras had to be typed by hand.
  - An already saved DVR keeps its channels: add the IP camera number to **Canales** (Channels), for example `1-16, 17`, or leave the field empty and save again.

### Added
- **Genérico (RTSP)** (Generic) brand as an extra for other brands: you type the video path and the channels.
- `tool/probar_dvr.py --todos`: checks light and high quality on every channel and reports which ones fail.

## [1.0.1] - 2026-09-30

Bug-fix release. Installs over 1.0.0 keeping your settings.

### Stability
- Cameras on a page are no longer opened all at once: they open one by one over about 3 seconds. This prevents some TVs from freezing or rebooting when changing page or opening a camera full screen.
- When opening a camera full screen (and when going back to the grid), the app waits for the previous videos to close before opening the next one.
- New options under **Pantalla** (Display):
  - **High quality in full screen**: when turned off, full screen uses the light-quality stream.
  - **Hardware decoding**: when turned off, video is decoded in software. For TVs that freeze or reboot.

### Remote control
- When changing page with the arrows in the top bar, the cursor stays on the arrow so you can keep going (it used to jump to the first camera). Automatic page switching doesn't move the cursor out of the bar either.
- The selected item is highlighted in amber (buttons get an amber background), so it's visible from a distance.

### Browser setup
- More compact DVR form: each field is only as wide as it needs to be (IP, port, username, password), and it takes fewer rows on phones.
- Clearer **Probar** (Test) result: if everything works only "✓ funciona · N cámaras" is shown; if something fails only the errors are shown. Messages are cleared when you edit the DVR, save it, or press ✕.
- Shorter connection-test messages (also in "Administrar DVRs" on the TV).

## [1.0.0] - 2026-09-25

First public release.

- Paged camera grid (1, 4, 6, 9 or 16 per page), with optional automatic page switching.
- Several DVRs at once, with camera names taken from the DVR itself.
- Camera groups across different DVRs, and a picker for what to watch: everything, a group or a single DVR.
- Full screen in main-stream quality.
- Setup from a browser on another device on the same network, with a connection test per DVR.
- Optional PIN.
