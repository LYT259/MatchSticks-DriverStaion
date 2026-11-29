# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | **Français** | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

MatchSticks Driver Station est une **driver station FRC native pour macOS**, gratuite, pensée pour les équipes qui veulent piloter leur robot depuis un Mac. Elle communique avec **roboRIO 1.0 et roboRIO 2.0** (protocole NI) et, à titre expérimental, avec **SystemCore** (MRCCOMM V2), et elle suit le langage de conception d'Apple : on se croit dans une vraie app Mac, pas dans un portage.

[**Télécharger la dernière version**](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [**Donner une Star sur GitHub**](https://github.com/LYT259/MatchSticks-DriverStaion) · [Signaler un problème](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ **Practice Only.** Les driver stations tierces ne sont pas autorisées en compétition officielle (règles R710 / R901). MatchSticks Driver Station est un outil d'entraînement, de débogage et de test sur banc.

## Premier pas

1. **Téléchargez** le `.dmg` pour macOS depuis la [page des Releases](https://github.com/LYT259/MatchSticks-DriverStaion/releases) et glissez **MatchSticks Driver Station** dans **Applications**.
2. **Ouvrez-la une fois.** Sous macOS 15 ou plus, confirmez dans **Réglages Système → Confidentialité et sécurité → « Ouvrir quand même »** (l'app est distribuée gratuitement sans notarisation ; une seule fois par Mac).
3. **Connectez le robot.** Saisissez le numéro d'équipe, choisissez roboRIO ou SystemCore et autorisez l'accès au **Réseau local** quand macOS le demande : si le robot est injoignable, c'est la première chose à vérifier. Pas encore de robot ? Lancez le **simulateur roboRIO intégré** depuis la page Connection et pilotez un robot virtuel.

L'interface est disponible en **chinois simplifié et en anglais**.

## Ce que vous pouvez faire

- **Piloter** : Teleop / Autonomous / Test, Enable / Disable, **E-Stop** avec le son de la corne du FMS, réinitialisation de l'E-Stop, station d'alliance et chrono de match, **Reboot roboRIO** et **Restart Robot Code** à distance.
- **S'entraîner comme en match** : la timeline Practice rejoue les calendriers 2022–2026 avec les audios de phase, des durées de segment ajustables et l'A-Stop, pour répéter un match complet sans FMS.
- **Se connecter de partout** : roboRIO via mDNS, `10.T.E.2` statique, USB ou IP manuelle ; la radio (OM5P ou routeurs tiers comme le Cudy TR1200) est vérifiée avant le robot ; fonctionne derrière le proxy système et le mode TUN de Clash Verge sans règle supplémentaire.
- **Utiliser votre propre manette** : tout joystick ou gamepad HID (Attack3, Extreme 3D Pro, Xbox, PlayStation, Logitech, DireWolf 4 et d'autres) avec son visuel réel, les axes / boutons / POV en direct, l'ordre des emplacements et le verrouillage d'emplacement.
- **Voir ce que voit le robot** : une page Robot avec la qualité du lien et la perte de paquets, le CPU par cœur, la mémoire, le disque, l'état du bus CAN, les défauts d'alimentation et les informations de version, plus des courbes d'historique de batterie, de CPU et de qualité de lien.
- **Lire le robot** : console, messages d'erreur et flux d'événements de la driver station au même endroit.
- **Garder une trace** : chaque connexion écrit des fichiers `.dslog` et `.wpilog` ouvrables directement dans AdvantageScope ; les captures de paquets peuvent être enregistrées et rejouées contre le simulateur.
- **Rester en sécurité** : Enable est refusé sans connexion, E-Stop verrouillé ou watchdog déclenché ; le robot est désactivé automatiquement si la communication tombe ou si l'app se fige.
- **Mini Driver Station** : une petite fenêtre toujours visible avec l'état, Enable / Disable / E-Stop et la batterie, pour un deuxième écran.
- **WebUI intégrée** : `http://127.0.0.1:6768` sur le Mac affiche les journaux, les réglages et l'état de sécurité depuis un navigateur.
- **Raccourcis** : `Space` E-Stop · `Enter` Disable · `[ + ] + \` Enable · `Esc + I` réinitialisation E-Stop · `F1` rescanner les manettes.

## Téléchargement

| Plateforme | Téléchargement |
| --- | --- |
| macOS 14+ (Apple Silicon et Intel) | `MatchSticks-DriverStaion-<version>.dmg` — universal, dans la section **Assets** de chaque release |
| Windows | **Indisponible** — Windows ne fait partie que de la matrice de tests automatisés ; il n'y a pas d'app installable |
| Linux | **Indisponible** — Linux ne fait partie que de la matrice de tests automatisés ; il n'y a pas d'app installable |

Vérifiez le téléchargement avec le fichier `SHA256SUMS` du même release (`shasum -a 256 -c SHA256SUMS`).

## Comment mettre à jour

- L'app recherche les mises à jour au lancement et **télécharge les nouvelles versions en arrière-plan**. Un bouton rond de téléchargement apparaît dans la barre d'outils ; cliquez pour voir la progression de 0 % à 100 %, puis cliquez à nouveau pour **redémarrer et installer**.
- Choisissez le canal **stable** ou **beta** dans les Réglages. Les deux canaux lisent la même source de versions ; les versions beta ne sont proposées qu'aux utilisateurs du canal beta.
- Redémarrer pour une mise à jour est bloqué tant que le robot est **activé**, **connecté** ou que l'**E-Stop est verrouillé** ; le bouton explique pourquoi. Pas de mise à jour forcée, pas de dialogue plein écran.
- Si GitHub est inaccessible (par exemple juste après avoir rejoint le réseau de la radio du robot), l'app continue de réessayer en arrière-plan et ne dérange jamais.
- **Vous arrivez de la v0.1.0-alpha.7 ou d'une version antérieure ?** La clé de signature des mises à jour a été renouvelée en novembre 2026, donc ces versions ne peuvent pas vérifier les nouvelles mises à jour : installez **manuellement une fois** la v0.1.0-beta.20261128.1 ou une version ultérieure ; ensuite, les mises à jour intégrées refonctionnent.

## Problèmes connus et limites

- **Practice Only** : pas pour les compétitions officielles.
- **macOS uniquement.** Windows et Linux sont validés au niveau du cœur de protocole, mais n'ont pas d'app installable.
- **La mise en service sur robot réel est encore en cours** : la vibration physique des manettes ou le flux caméra de SystemCore, par exemple, sont implémentés côté protocole et attendent une vérification sur banc (voir la liste de banc du dépôt).
- **Les mises à jour intégrées contre la source GitHub réelle n'ont pas encore été vérifiées sur un client réel** ; le miroir Cloudflare n'est pas encore déployé. Si aucune mise à jour n'apparaît, téléchargez le `.dmg` depuis la page des Releases.

## Confidentialité

- L'app s'exécute entièrement sur votre Mac. Les connexions au robot, les journaux et les captures restent sur cet ordinateur.
- Le seul trafic réseau, en dehors du robot, est la **vérification des mises à jour**, qui télécharge la source de versions depuis GitHub. Rien concernant votre robot ou votre équipe n'est envoyé.

## Langues de la documentation

Le README et les notes de version sont disponibles en **English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) et עברית**. L'app elle-même parle **chinois simplifié et anglais**.

## Retours et aide

- Un bug ou une idée ? Ouvrez un [issue](https://github.com/LYT259/MatchSticks-DriverStaion/issues).
- Si MatchSticks Driver Station aide votre équipe, [donnez-lui une Star](https://github.com/LYT259/MatchSticks-DriverStaion).

## Pour les développeurs

Instructions de compilation, structure du dépôt, modèle de branches, porte de validation sur trois plateformes et règles de release se trouvent dans [docs/development.md](docs/development.md) et [docs/release-kit.md](docs/release-kit.md) ; les décisions d'architecture, dans [docs/decisions/](docs/decisions/).

## Licence et attribution

- Licence : **Apache-2.0** (voir [LICENSE](LICENSE)).
- Sources des faits de protocole : [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md) et [frcnetworking.readthedocs.io](https://frcnetworking.readthedocs.io/).
- MatchSticks Driver Station est un projet indépendant, non affilié à FIRST ni à Apple.
