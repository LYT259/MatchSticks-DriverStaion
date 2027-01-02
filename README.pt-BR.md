# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | **Português (Brasil)** | [עברית](README.he.md)

Uma driver station gratuita para equipes FRC que usam Mac. Fala com o roboRIO 1.0 e 2.0 pelo protocolo NI e, de forma experimental, com o SystemCore (MRCCOMM V2). A interface segue a linguagem de design da Apple e vem em chinês simplificado e inglês.

[Baixar](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [Star](https://github.com/LYT259/MatchSticks-DriverStaion) · [Issues](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ Apenas para prática. Driver stations de terceiros não são permitidas em competições oficiais (R710 / R901).

## O que faz

- Modos Teleop, Autonomous e Test, Enable / Disable, E-Stop com a buzina do FMS, estação de aliança e cronômetro de partida, reinício remoto do roboRIO ou do código do robô.
- Uma linha do tempo Practice que reproduz os cronogramas 2022–2026 com áudios de fase, segmentos ajustáveis e A-Stop, para ensaiar uma partida completa sem FMS.
- Conexão por mDNS, `10.T.E.2`, USB ou IP manual. O rádio (OM5P, Cudy TR1200 e outros roteadores de terceiros) é verificado primeiro. No tutorial do Cudy, deixe Radio IP em branco: a DS sonda `10.T.E.1` e o roboRIO usa `10.T.E.2` via vínculo IP/MAC. Funciona atrás dos proxies e do modo TUN do Clash Verge sem regras extras; veja `docs/bench-checklist.md`.
- Qualquer joystick ou gamepad HID, com a arte real do controle, eixos e botões ao vivo, ordem dos slots e bloqueio de slot.
- Uma página Robot com qualidade do enlace, CPU, memória, disco, estado do CAN, falhas de alimentação e gráficos históricos de bateria, CPU e enlace.
- Console do robô, mensagens de erro e eventos da driver station em um só lugar. Cada conexão grava arquivos `.dslog` e `.wpilog` que abrem no AdvantageScope.
- Enable é recusado sem conexão, com E-Stop travado, com o watchdog disparado ou sem o listener global de parada pronto. Enable e Practice exigem Input Monitoring. Perder a permissão ou o listener, ou ativar Secure Event Input, desabilita as saídas e interrompe Practice.
- Uma janela Mini Driver Station sempre visível, uma WebUI local em `http://127.0.0.1:6768` e o atalho `[ + ] + \` para Enable.
- Durante Enable ou Practice, Space aciona E-Stop e Return ou Enter do teclado numérico desabilita de qualquer app, mesmo ao editar um campo. O texto incompleto não é enviado.
- Um simulador roboRIO integrado, então todo o fluxo funciona sem robô.

## Download

| Plataforma | Download |
| --- | --- |
| macOS 14+ (Apple Silicon e Intel) | `MatchSticks-DriverStaion-<versão>.dmg`, universal, em Assets de cada release |
| Windows | Não disponível. Windows faz parte apenas da matriz de testes automatizados. |
| Linux | Não disponível. Linux faz parte apenas da matriz de testes automatizados. |

Confira o arquivo com o `SHA256SUMS` do mesmo release.

## Instalação

1. Abra o `.dmg` e arraste o app para Applications.
2. No macOS 15 ou posterior, permita uma vez em Ajustes do Sistema → Privacidade e Segurança → «Abrir mesmo assim». O app é gratuito e não notarizado.
3. Digite o número da equipe, escolha roboRIO ou SystemCore e permita Rede Local quando pedido. Se o robô não for encontrado, verifique essa permissão primeiro.
4. Abra Permissions & Help, permita Input Monitoring e clique em Check Again. Se o listener continuar indisponível, feche e abra o app novamente. Somente sondas automatizadas do simulador loopback são isentas; conexões manuais ao simulador também exigem essa permissão.

## Atualizações

O app consulta o GitHub ao abrir e baixa as novas versões em segundo plano. Durante o download, uma pequena pílula azul mostra a porcentagem. Um círculo azul significa que a atualização está pronta; clique uma vez para reiniciar e instalar. Um cadeado aparece enquanto o robô está habilitado, conectado ou com o E-Stop travado. Escolha o canal stable ou beta nos Ajustes. Se houver uma atualização pronta ao sair, ela é instalada no encerramento.

Versões até a v0.1.0-alpha.7 não conseguem verificar a nova assinatura de atualização. Instale manualmente a v0.1.0-beta.20261128.1 ou posterior uma vez; depois disso, as atualizações integradas voltam a funcionar.

## Limites

- Não para competições oficiais.
- Somente macOS.
- A colocação em serviço com o robô real segue em andamento; a vibração do controle e o fluxo de câmera do SystemCore aguardam verificação de bancada.
- As teclas de parada e os bloqueios de habilitação foram verificados apenas por testes automatizados e pelo simulador local. O aviso real de Input Monitoring, as teclas reais em segundo plano e o hardware real do robô ainda não foram testados.
- As atualizações integradas contra o GitHub real ainda não foram verificadas em um cliente real. Se nada aparecer, baixe o `.dmg`.

## Privacidade

Tudo roda no seu Mac. Conexões com o robô, logs e capturas ficam lá. A cada habilitação, um log de diagnóstico também é salvo no seu Mac e apagado depois de 14 dias. A opção “Compartilhar dados de diagnóstico” vem desligada por padrão. Se você ligá-la, esse log é enviado ao desenvolvedor quando cada habilitação termina. Ele contém o número da sua equipe e o endereço IP do robô, mas não contém a entrada do controle nem a saída do programa do robô. O único outro tráfego de rede é a verificação de atualizações no GitHub.

## Idiomas

Este README e as notas de versão existem em English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) e עברית. O app em si está apenas em chinês simplificado e inglês.

## Desenvolvedores

Instruções de compilação, modelo de branches, porta de validação e regras de release em [docs/development.md](docs/development.md) e [docs/release-kit.md](docs/release-kit.md).

## Licença

Apache-2.0. Veja [LICENSE](LICENSE). Referências do protocolo: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md). Sem afiliação com a FIRST ou a Apple.
