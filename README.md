# Strix

App de iPhone para hablar con Claude y ChatGPT desde las gafas de Meta AI: la gafa toma la foto, eliges asistente por su nombre y oyes la respuesta. **Dot** es ChatGPT y **Duet** es Claude.

Creada por Nicolás Lette. Deriva de [VisionClaude](https://github.com/marqdomi/visionclaude-glasses) de Marq Domi, con licencia MIT; su documentación está en [docs/visionclaude](docs/visionclaude).

> Estado: versión 1.3.0 en pruebas. La entrada con ChatGPT y la cámara por Wi-Fi aún no se han verificado con gafas reales.

## Cómo se conecta

| Asistente | Con tu membresía | Con clave de API (opcional) |
|---|---|---|
| Dot | Entrada con tu cuenta de ChatGPT Plus o Pro | Clave de OpenAI |
| Duet | Tu propio Claude Code, en tu PC o tu servidor | Clave de Anthropic |

Strix no ofrece entrar con una cuenta de Claude: Anthropic no lo permite en apps de terceros. Por eso Duet usa el Claude Code de cada persona, sin modificar y con su propia sesión.

## Privacidad

- Las claves, los códigos y la sesión de ChatGPT se guardan en el llavero del iPhone.
- Strix no tiene servidores propios. Lo que dices y tus fotos van solo al asistente que eliges.
- La lista de fallos se queda en el iPhone y no incluye conversaciones, fotos ni claves.

Política completa: [PRIVACY.md](PRIVACY.md).

## Compilar

Necesitas un equipo de pago de Apple Developer, Xcode y [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. Copia `ClaudeVision/ios/Config/Local.xcconfig.example` como `Local.xcconfig` y pon tu equipo y tu identificador.
2. Añade ahí `META_APP_ID` y `META_CLIENT_TOKEN` del [Wearables Developer Center](https://wearables.developer.meta.com). Con 0 y vacío solo funciona en el modo de desarrollador de Meta AI.
3. En `ClaudeVision/ios`, ejecuta `xcodegen generate` y abre el proyecto.

`Local.xcconfig` y los archivos `.env` no se suben a Git. No publiques claves en incidencias ni en capturas.

## Licencia

[MIT](LICENSE). Los SDK de Meta tienen sus propias condiciones. Strix no está afiliada a Meta, OpenAI ni Anthropic.
