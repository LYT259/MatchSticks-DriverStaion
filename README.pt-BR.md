# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | [Français](README.fr.md) | [Türkçe](README.tr.md) | **Português (Brasil)** | [עברית](README.he.md)

MatchSticks Driver Station é uma **driver station FRC nativa para macOS**, gratuita, feita para equipes que querem dirigir o robô a partir de um Mac. Ela fala com **roboRIO 1.0 e roboRIO 2.0** (protocolo NI) e, de forma experimental, com **SystemCore** (MRCCOMM V2), e segue a linguagem de design da Apple — parece um app de Mac de verdade, não uma versão portada.

[**Baixar a versão mais recente**](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [**Dar uma Star no GitHub**](https://github.com/LYT259/MatchSticks-DriverStaion) · [Relatar um problema](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ **Apenas para prática.** Driver stations de terceiros não são permitidas em competições oficiais (regras R710 / R901). MatchSticks Driver Station é uma ferramenta para prática, depuração e testes de bancada.

## Primeiros passos

1. **Baixe** o `.dmg` para macOS na [página de Releases](https://github.com/LYT259/MatchSticks-DriverStaion/releases) e arraste **MatchSticks Driver Station** para **Applications**.
2. **Abra uma vez.** No macOS 15 ou posterior, confirme em **Ajustes do Sistema → Privacidade e Segurança → «Abrar mesmo assim»** (o app é distribuído gratuitamente sem notarização; acontece uma vez por Mac).
3. **Conecte o robô.** Digite o número da equipe, escolha roboRIO ou SystemCore e permita o acesso à **Rede Local** quando o macOS pedir — se o robô não for encontrado, essa permissão é a primeira coisa a verificar. Ainda sem robô? Inicie o **simulador roboRIO integrado** na página Connection e dirija um robô virtual.

A interface está disponível em **chinês simplificado e inglês**.

## O que você pode fazer

- **Dirigir** — Teleop / Autonomous / Test, Enable / Disable, **E-Stop** com o som da buzina do FMS, reinício do E-Stop, estação de aliança e cronômetro de partida, **Reboot roboRIO** e **Restart Robot Code** remotos.
- **Praticar como em uma partida de verdade** — a linha do tempo Practice reproduz os cronogramas 2022–2026 com áudios de fase, durações de segmento ajustáveis e A-Stop, para ensaiar uma partida completa sem FMS.
- **Conectar de qualquer lugar** — roboRIO via mDNS, `10.T.E.2` estático, USB ou IP manual; o rádio (OM5P ou roteadores de terceiros como o Cudy TR1200) é verificado antes do robô; funciona atrás do proxy do sistema e do modo TUN do Clash Verge sem regras extras.
- **Usar o seu próprio controle** — qualquer joystick ou gamepad HID (Attack3, Extreme 3D Pro, Xbox, PlayStation, Logitech, DireWolf 4 e outros) com a arte real do controle, eixos / botões / POV ao vivo, ordem dos slots e bloqueio de slot.
- **Ver o que o robô vê** — uma página Robot com qualidade do enlace e perda de pacotes, CPU por núcleo, memória, disco, saúde do barramento CAN, falhas de alimentação e informações de versão, além de gráficos históricos de bateria, CPU e qualidade do enlace.
- **Ler o robô** — console, mensagens de erro e fluxo de eventos da driver station em um só lugar.
- **Deixar registro** — cada conexão grava arquivos `.dslog` e `.wpilog` que abrem direto no AdvantageScope; capturas de pacotes podem ser gravadas e reproduzidas contra o simulador.
- **Ficar em segurança** — Enable é recusado sem conexão, com E-Stop travado ou com o watchdog disparado; o robô é desabilitado automaticamente se a comunicação cair ou o app travar.
- **Mini Driver Station** — uma pequena janela sempre visível com status, Enable / Disable / E-Stop e bateria, para uma segunda tela.
- **WebUI integrada** — `http://127.0.0.1:6768` no Mac mostra logs, ajustes e estado de segurança pelo navegador.
- **Atalhos** — `Space` E-Stop · `Enter` Disable · `[ + ] + \` Enable · `Esc + I` reinício do E-Stop · `F1` reescanear controles.

## Download

| Plataforma | Download |
| --- | --- |
| macOS 14+ (Apple Silicon e Intel) | `MatchSticks-DriverStaion-<versão>.dmg` — universal, na seção **Assets** de cada release |
| Windows | **Não disponível** — Windows faz parte apenas da matriz de testes automatizados; não há um app instalável |
| Linux | **Não disponível** — Linux faz parte apenas da matriz de testes automatizados; não há um app instalável |

Verifique o download com o arquivo `SHA256SUMS` do mesmo release (`shasum -a 256 -c SHA256SUMS`).

## Como atualizar

- O app verifica atualizações ao abrir e **baixa as novas versões em segundo plano**. Um botão redondo de download aparece na barra de ferramentas; clique para ver o progresso de 0 % a 100 % e clique de novo para **reiniciar e instalar**.
- Escolha o canal **stable** ou **beta** nos Ajustes. Os dois canais leem a mesma fonte de versões; builds beta só são oferecidos a usuários do canal beta.
- Reiniciar para uma atualização é bloqueado enquanto o robô está **habilitado**, **conectado** ou com o **E-Stop travado** — o botão explica por quê. Não há atualizações forçadas nem diálogos em tela cheia.
- Se o GitHub estiver inacessível (por exemplo, logo depois de entrar na rede do rádio do robô), o app continua tentando em segundo plano e nunca atrapalha.
- **Vindo da v0.1.0-alpha.7 ou anterior?** A chave de assinatura das atualizações foi trocada em novembro de 2026, então essas versões não conseguem verificar atualizações novas — instale **manualmente uma vez** a v0.1.0-beta.20261128.1 ou posterior; depois disso, as atualizações integradas voltam a funcionar.

## Problemas conhecidos e limitações

- **Apenas para prática** — não para competições oficiais.
- **Somente macOS.** Windows e Linux são validados no nível do núcleo de protocolo, mas não têm um app instalável.
- **A colocação em serviço com o robô real ainda está em andamento** — itens como vibração física do controle e o fluxo de câmera do SystemCore estão implementados no lado do protocolo e aguardam verificação de bancada (veja a lista de bancada no repositório).
- **As atualizações integradas contra a fonte real do GitHub ainda não foram verificadas em um cliente real**; o espelho Cloudflare ainda não foi implantado. Se uma atualização não aparecer, baixe o `.dmg` na página de Releases.

## Privacidade

- O app roda inteiramente no seu Mac. Conexões com o robô, logs e capturas ficam neste computador.
- O único tráfego de rede, além do robô, é a **verificação de atualizações**, que baixa a fonte de versões do GitHub. Nada sobre o seu robô ou equipe é enviado.

## Idiomas da documentação

O README e as notas de versão estão disponíveis em **English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) e עברית**. O app em si fala **chinês simplificado e inglês**.

## Feedback e suporte

- Achou um bug ou tem uma ideia? Abra uma [issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues).
- Se o MatchSticks Driver Station ajuda a sua equipe, [dé uma Star](https://github.com/LYT259/MatchSticks-DriverStaion).

## Para desenvolvedores

Instruções de compilação, estrutura do repositório, modelo de branches, porta de validação em três plataformas e regras de release estão em [docs/development.md](docs/development.md) e [docs/release-kit.md](docs/release-kit.md); as decisões de arquitetura, em [docs/decisions/](docs/decisions/).

## Licença e atribuição

- Licença: **Apache-2.0** (veja [LICENSE](LICENSE)).
- Fontes dos fatos do protocolo: [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md) e [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/).
- MatchSticks Driver Station é um projeto independente e não é afiliado à FIRST nem à Apple.
