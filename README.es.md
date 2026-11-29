# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | **Español** | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

MatchSticks Driver Station es una **driver station FRC nativa para macOS**, gratuita, pensada para los equipos que quieren conducir su robot desde un Mac. Habla con **roboRIO 1.0 y roboRIO 2.0** (protocolo NI) y, de forma experimental, con **SystemCore** (MRCCOMM V2), y sigue el lenguaje de diseño de Apple: se siente como una app de Mac, no como un port.

[**Descargar la última versión**](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [**Dar una Star en GitHub**](https://github.com/LYT259/MatchSticks-DriverStaion) · [Reportar un problema](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ **Solo para prácticas.** Las driver stations de terceros no están permitidas en competiciones oficiales (reglas R710 / R901). MatchSticks Driver Station es una herramienta para practicar, depurar y probar en el banco.

## Primeros pasos

1. **Descarga** el `.dmg` para macOS desde la [página de Releases](https://github.com/LYT259/MatchSticks-DriverStaion/releases) y arrastra **MatchSticks Driver Station** a **Applications**.
2. **Ábrela una vez.** En macOS 15 o posterior, confirma en **Ajustes del Sistema → Privacidad y seguridad → «Abrir de todos modos»** (la app se distribuye gratis sin notarización; ocurre una vez por Mac).
3. **Conecta el robot.** Escribe el número de equipo, elige roboRIO o SystemCore y permite el acceso a **Red local** cuando macOS lo pida: si no llega al robot, ese permiso es lo primero que debes revisar. ¿Todavía no tienes robot? Inicia el **simulador roboRIO integrado** desde la página Connection y conduce un robot virtual.

La interfaz está disponible en **chino simplificado e inglés**.

## Qué puedes hacer

- **Conducir**: Teleop / Autonomous / Test, Enable / Disable, **E-Stop** con el sonido de la bocina del FMS, reinicio del E-Stop, estación de alianza y cronómetro de partido, **Reboot roboRIO** y **Restart Robot Code** remotos.
- **Practicar como en un partido real**: la línea de tiempo Practice reproduce los calendarios 2022–2026 con audio de fases, duraciones de segmento ajustables y A-Stop, para ensayar un partido completo sin FMS.
- **Conectar desde cualquier sitio**: roboRIO por mDNS, `10.T.E.2` estática, USB o IP manual; la radio (OM5P o routers de terceros como Cudy TR1200) se comprueba antes que el robot; funciona detrás del proxy del sistema y del modo TUN de Clash Verge sin reglas adicionales.
- **Usa tu propio mando**: cualquier joystick o gamepad HID (Attack3, Extreme 3D Pro, Xbox, PlayStation, Logitech, DireWolf 4 y más) con su imagen real, ejes / botones / POV en vivo, orden de ranuras y bloqueo de ranura.
- **Ver lo que ve el robot**: una página Robot con calidad de enlace y pérdida de paquetes, CPU por núcleo, memoria, disco, estado del bus CAN, fallos de alimentación e información de versión, más gráficas históricas de batería, CPU y calidad de enlace.
- **Leer el robot**: consola, mensajes de error y flujo de eventos de la driver station en un solo lugar.
- **Dejar constancia**: cada conexión escribe archivos `.dslog` y `.wpilog` que puedes abrir directamente en AdvantageScope; las capturas de paquetes se pueden grabar y reproducir contra el simulador.
- **Estar seguro**: Enable se rechaza sin conexión, con el E-Stop activado o con el watchdog disparado; el robot se deshabilita solo si se pierde la comunicación o la app se congela.
- **Mini Driver Station**: una pequeña ventana siempre visible con estado, Enable / Disable / E-Stop y batería, para una segunda pantalla.
- **WebUI integrada**: `http://127.0.0.1:6768` en el Mac muestra registros, ajustes y estado de seguridad desde el navegador.
- **Atajos**: `Space` E-Stop · `Enter` Disable · `[ + ] + \` Enable · `Esc + I` reinicio del E-Stop · `F1` reescanear mandos.

## Descarga

| Plataforma | Descarga |
| --- | --- |
| macOS 14+ (Apple Silicon e Intel) | `MatchSticks-DriverStaion-<versión>.dmg` — universal, en la sección **Assets** de cada release |
| Windows | **No disponible** — Windows solo forma parte de la matriz de pruebas automatizadas; no hay una app instalable |
| Linux | **No disponible** — Linux solo forma parte de la matriz de pruebas automatizadas; no hay una app instalable |

Verifica la descarga con el archivo `SHA256SUMS` del mismo release (`shasum -a 256 -c SHA256SUMS`).

## Cómo actualizar

- La app comprueba si hay actualizaciones al arrancar y **descarga las versiones nuevas en segundo plano**. Aparece un botón redondo de descarga en la barra de herramientas; púlsalo para ver el progreso del 0 % al 100 % y vuelve a pulsarlo para **reiniciar e instalar**.
- Elige el canal **stable** o **beta** en Ajustes. Ambos canales leen la misma fuente de versiones; las versiones beta solo se ofrecen a los usuarios del canal beta.
- Reiniciar para actualizar se bloquea mientras el robot está **habilitado**, **conectado** o con el **E-Stop activado**; el botón explica por qué. No hay actualizaciones forzadas ni diálogos a pantalla completa.
- Si GitHub no está accesible (por ejemplo, justo después de unirse a la red de la radio del robot), la app sigue reintentando en segundo plano y nunca estorba.
- **¿Vienes de la v0.1.0-alpha.7 o anterior?** La clave de firma de actualizaciones se rotó en noviembre de 2026, así que esas versiones no pueden verificar las actualizaciones nuevas: instala **manualmente una vez** la v0.1.0-beta.20261128.1 o posterior; después, las actualizaciones integradas vuelven a funcionar.

## Problemas conocidos y limitaciones

- **Solo para prácticas**: no para competiciones oficiales.
- **Solo macOS.** Windows y Linux se validan a nivel del núcleo de protocolo, pero no tienen una app instalable.
- **La puesta en marcha con el robot real sigue en curso**: cosas como la vibración física de los mandos o el flujo de cámara de SystemCore están implementadas en el lado del protocolo y esperan verificación en banco (ver la lista de banco del repositorio).
- **Las actualizaciones integradas contra la fuente real de GitHub aún no se han verificado en un cliente real**; el espejo de Cloudflare aún no está desplegado. Si no aparece una actualización, descarga el `.dmg` desde la página de Releases.

## Privacidad

- La app se ejecuta por completo en tu Mac. Las conexiones al robot, los registros y las capturas se quedan en este ordenador.
- El único tráfico de red aparte del robot es la **comprobación de actualizaciones**, que descarga la fuente de versiones desde GitHub. No se sube nada sobre tu robot ni sobre tu equipo.

## Idiomas de la documentación

El README y las notas de versión están disponibles en **English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) y עברית**. La app misma habla **chino simplificado e inglés**.

## Comentarios y ayuda

- ¿Encontraste un error o tienes una idea? Abre un [issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues).
- Si MatchSticks Driver Station ayuda a tu equipo, [dale una Star](https://github.com/LYT259/MatchSticks-DriverStaion).

## Para desarrolladores

Las instrucciones de compilación, la estructura del repositorio, el modelo de ramas, la puerta de validación en tres plataformas y las reglas de release están en [docs/development.md](docs/development.md) y [docs/release-kit.md](docs/release-kit.md); las decisiones de arquitectura, en [docs/decisions/](docs/decisions/).

## Licencia y atribución

- Licencia: **Apache-2.0** (ver [LICENSE](LICENSE)).
- Fuentes de los hechos del protocolo: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md) y [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/).
- MatchSticks Driver Station es un proyecto independiente y no está afiliado a FIRST ni a Apple.
