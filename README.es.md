# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | **Español** | [Français](README.fr.md) | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

Una driver station gratuita para equipos FRC que usan Mac. Habla con roboRIO 1.0 y 2.0 por el protocolo NI y, de forma experimental, con SystemCore (MRCCOMM V2). La interfaz sigue el lenguaje de diseño de Apple y está en chino simplificado e inglés.

[Descargar](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [Star](https://github.com/LYT259/MatchSticks-DriverStaion) · [Issues](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ Solo para prácticas. Las driver stations de terceros no están permitidas en competiciones oficiales (R710 / R901).

## Qué hace

- Modos Teleop, Autonomous y Test, Enable / Disable, E-Stop con la bocina del FMS, estación de alianza y cronómetro de partido, reinicio remoto del roboRIO o del código del robot.
- Una línea de tiempo Practice que reproduce los calendarios 2022–2026 con audio de fases, segmentos ajustables y A-Stop, para ensayar un partido completo sin FMS.
- Conexión por mDNS, `10.T.E.2`, USB o IP manual. Primero se comprueba la radio (OM5P, Cudy TR1200 y otros routers de terceros). En el tutorial de Cudy deja Radio IP vacío: la DS sondea `10.T.E.1` y el roboRIO usa `10.T.E.2` por enlace IP/MAC. Funciona detrás de los proxies y del TUN de Clash Verge sin reglas extra; ver `docs/bench-checklist.md`.
- Cualquier joystick o gamepad HID, con la imagen real del mando, ejes y botones en vivo, orden de ranuras y bloqueo de ranura.
- Una página Robot con calidad de enlace, CPU, memoria, disco, estado del CAN, fallos de alimentación y gráficas históricas de batería, CPU y enlace.
- Consola del robot, mensajes de error y eventos de la driver station en un solo lugar. Cada conexión escribe archivos `.dslog` y `.wpilog` que se abren en AdvantageScope.
- Enable se rechaza sin conexión, con E-Stop activado, con el watchdog disparado o si el listener global de parada no está listo. Enable y Practice requieren Input Monitoring. Si se pierde el permiso o el listener, o se activa Secure Event Input, la app deshabilita las salidas y detiene Practice.
- Una ventana Mini Driver Station siempre visible, una WebUI local en `http://127.0.0.1:6768` y el atajo `[ + ] + \` para Enable.
- Durante Enable o Practice, Space activa E-Stop y Return o Enter del teclado numérico deshabilita desde cualquier app, incluso al editar un campo. Los cambios incompletos no se envían.
- Un simulador roboRIO integrado, así que todo el flujo funciona sin robot.

## Descarga

| Plataforma | Descarga |
| --- | --- |
| macOS 14+ (Apple Silicon e Intel) | `MatchSticks-DriverStaion-<versión>.dmg`, universal, en Assets de cada release |
| Windows | No disponible. Windows solo está en la matriz de pruebas automatizadas. |
| Linux | No disponible. Linux solo está en la matriz de pruebas automatizadas. |

Comprueba el archivo con `SHA256SUMS` del mismo release.

## Instalación

1. Abre el `.dmg` y arrastra la app a Applications.
2. En macOS 15 o posterior, permítela una vez en Ajustes del Sistema → Privacidad y seguridad → «Abrir de todos modos». La app es gratuita y no está notarizada.
3. Escribe el número de equipo, elige roboRIO o SystemCore y permite Red local cuando lo pida. Si no encuentra el robot, revisa primero ese permiso.
4. Abre Permissions & Help, permite Input Monitoring y pulsa Check Again. Si el listener sigue sin estar listo, cierra y vuelve a abrir la app. Solo las sondas automáticas del simulador loopback están exentas; las conexiones manuales al simulador también necesitan este permiso.

## Actualizaciones

La app consulta GitHub al arrancar y descarga las versiones nuevas en segundo plano. Durante la descarga, una píldora azul muestra el porcentaje. Un círculo azul indica que la actualización está lista; haz clic una vez para reiniciar e instalar. Aparece un candado mientras el robot está habilitado, conectado o con el E-Stop activado. Elige el canal stable o beta en Ajustes. Si hay una actualización lista al salir, se instala al salir.

Las versiones hasta la v0.1.0-alpha.7 no pueden verificar la nueva firma de actualizaciones. Instala a mano la v0.1.0-beta.20261128.1 o posterior una vez; después, las actualizaciones integradas vuelven a funcionar.

## Límites

- No para competiciones oficiales.
- Solo macOS.
- La puesta en marcha con el robot real sigue en curso; la vibración de los mandos y el flujo de cámara de SystemCore esperan verificación en banco.
- Las teclas de parada y los bloqueos de habilitación solo se verificaron con pruebas automáticas y el simulador local. El aviso real de Input Monitoring, las pulsaciones reales en segundo plano y el hardware real del robot aún no se han probado.
- Las actualizaciones integradas contra GitHub real aún no se han verificado en un cliente real. Si no aparece nada, descarga el `.dmg`.

## Privacidad

Todo se ejecuta en tu Mac. Las conexiones al robot, los registros y las capturas se quedan ahí. Cada vez que habilitas también se guarda un registro de diagnóstico en tu Mac, que se borra a los 14 días. La opción «Compartir datos de diagnóstico» está desactivada por defecto. Si la activas, ese registro se sube al desarrollador cuando termina cada habilitación. Contiene tu número de equipo y la dirección IP del robot, pero no las entradas del mando ni la salida del programa del robot. El único otro tráfico de red es la comprobación de actualizaciones en GitHub.

## Idiomas

Este README y las notas de versión están en English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) y עברית. La app solo está en chino simplificado e inglés.

## Desarrolladores

Instrucciones de compilación, modelo de ramas, puerta de validación y reglas de release en [docs/development.md](docs/development.md) y [docs/release-kit.md](docs/release-kit.md).

## Licencia

Apache-2.0. Ver [LICENSE](LICENSE). Referencias del protocolo: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md). Sin afiliación con FIRST ni Apple.
