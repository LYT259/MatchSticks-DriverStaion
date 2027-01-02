# MatchSticks Driver Station

[English](README.md) | [简体中文](README.zh-CN.md) | [繁體中文（香港）](README.zh-Hant.md) | [Español](README.es.md) | **Français** | [Türkçe](README.tr.md) | [Português (Brasil)](README.pt-BR.md) | [עברית](README.he.md)

Une driver station gratuite pour les équipes FRC qui travaillent sur Mac. Elle parle au roboRIO 1.0 et 2.0 via le protocole NI et, à titre expérimental, à SystemCore (MRCCOMM V2). L'interface suit le langage de conception d'Apple et existe en chinois simplifié et en anglais.

[Télécharger](https://github.com/LYT259/MatchSticks-DriverStaion/releases) · [Star](https://github.com/LYT259/MatchSticks-DriverStaion) · [Issues](https://github.com/LYT259/MatchSticks-DriverStaion/issues)

> ⚠️ Practice Only. Les driver stations tierces ne sont pas autorisées en compétition officielle (R710 / R901).

## Ce qu'elle fait

- Modes Teleop, Autonomous et Test, Enable / Disable, E-Stop avec la corne du FMS, station d'alliance et chrono de match, redémarrage à distance du roboRIO ou du code du robot.
- Une timeline Practice qui rejoue les calendriers 2022–2026 avec les audios de phase, des segments réglables et l'A-Stop, pour répéter un match complet sans FMS.
- Connexion par mDNS, `10.T.E.2`, USB ou IP manuelle. La radio (OM5P, Cudy TR1200 et autres routeurs tiers) est vérifiée d'abord. Pour le tutoriel Cudy, laissez Radio IP vide : la DS sonde `10.T.E.1` et le roboRIO utilise `10.T.E.2` par liaison IP/MAC. Fonctionne derrière les proxys et le mode TUN de Clash Verge sans règle supplémentaire ; voir `docs/bench-checklist.md`.
- Tout joystick ou gamepad HID, avec l'image réelle du contrôleur, les axes et boutons en direct, l'ordre des emplacements et le verrouillage.
- Une page Robot avec la qualité du lien, le CPU, la mémoire, le disque, l'état du CAN, les défauts d'alimentation et des courbes d'historique de batterie, de CPU et de lien.
- Console du robot, messages d'erreur et événements de la driver station au même endroit. Chaque connexion écrit des fichiers `.dslog` et `.wpilog` qui s'ouvrent dans AdvantageScope.
- Enable est refusé sans connexion, avec E-Stop verrouillé, le watchdog déclenché ou le listener d'arrêt global indisponible. Enable et Practice nécessitent Input Monitoring. La perte de l'autorisation ou du listener, ou l'activation de Secure Event Input, désactive les sorties et arrête Practice.
- Une fenêtre Mini Driver Station toujours visible, une WebUI locale sur `http://127.0.0.1:6768` et le raccourci `[ + ] + \` pour Enable.
- Pendant Enable ou Practice, Space déclenche E-Stop et Return ou Entrée du pavé numérique désactive depuis n'importe quelle app, même pendant l'édition d'un champ. Le texte inachevé n'est pas envoyé.
- Un simulateur roboRIO intégré, pour parcourir tout le flux sans robot.

## Téléchargement

| Plateforme | Téléchargement |
| --- | --- |
| macOS 14+ (Apple Silicon et Intel) | `MatchSticks-DriverStaion-<version>.dmg`, universal, dans Assets de chaque release |
| Windows | Indisponible. Windows ne fait partie que de la matrice de tests automatisés. |
| Linux | Indisponible. Linux ne fait partie que de la matrice de tests automatisés. |

Vérifiez le fichier avec le `SHA256SUMS` du même release.

## Installation

1. Ouvrez le `.dmg` et glissez l'app dans Applications.
2. Sous macOS 15 ou plus, autorisez-la une fois dans Réglages Système → Confidentialité et sécurité → « Ouvrir quand même ». L'app est gratuite et non notarisée.
3. Saisissez le numéro d'équipe, choisissez roboRIO ou SystemCore et autorisez le Réseau local quand demandé. Si le robot n'est pas trouvé, vérifiez d'abord cette autorisation.
4. Ouvrez Permissions & Help, autorisez Input Monitoring, puis cliquez sur Check Again. Si le listener reste indisponible, quittez puis rouvrez l'app. Seules les sondes automatiques du simulateur loopback en sont exemptées ; les connexions manuelles au simulateur nécessitent aussi cette autorisation.

## Mises à jour

L'app interroge GitHub au lancement et télécharge les nouvelles versions en arrière-plan. Pendant le téléchargement, une petite pastille bleue affiche le pourcentage. Un cercle bleu signifie que la mise à jour est prête ; cliquez une fois pour redémarrer et installer. Un cadenas apparaît quand le robot est activé, connecté ou l'arrêt d'urgence enclenché. Choisissez le canal stable ou beta dans les Réglages. Si une mise à jour est prête quand vous quittez, elle s'installe à la fermeture.

Les versions jusqu'à la v0.1.0-alpha.7 ne peuvent pas vérifier la nouvelle signature de mise à jour. Installez à la main la v0.1.0-beta.20261128.1 ou une version plus récente une fois ; ensuite, les mises à jour intégrées refonctionnent.

## Limites

- Pas pour les compétitions officielles.
- macOS uniquement.
- La mise en service sur robot réel est en cours ; la vibration des manettes et le flux caméra de SystemCore attendent une vérification sur banc.
- Les touches d'arrêt et les verrous d'activation n'ont été vérifiés que par des tests automatisés et le simulateur local. L'invite réelle d'Input Monitoring, les touches réelles en arrière-plan et le matériel réel du robot n'ont pas encore été testés.
- Les mises à jour intégrées contre le vrai flux GitHub n'ont pas encore été vérifiées sur un client réel. Si rien n'apparaît, téléchargez le `.dmg`.

## Confidentialité

Tout tourne sur votre Mac. Les connexions au robot, les journaux et les captures restent dessus. À chaque activation, un journal de diagnostic est aussi enregistré sur votre Mac et supprimé au bout de 14 jours. L'option « Partager les données de diagnostic » est désactivée par défaut. Si vous l'activez, ce journal est envoyé au développeur à la fin de chaque activation. Il contient votre numéro d'équipe et l'adresse IP du robot, mais ni les entrées de la manette ni la sortie du programme du robot. Le seul autre trafic réseau est la vérification des mises à jour vers GitHub.

## Langues

Ce README et les notes de version existent en English, 简体中文, 繁體中文（香港）, Español, Français, Türkçe, Português (Brasil) et עברית. L'app elle-même est en chinois simplifié et anglais uniquement.

## Développeurs

Instructions de compilation, modèle de branches, porte de validation et règles de release dans [docs/development.md](docs/development.md) et [docs/release-kit.md](docs/release-kit.md).

## Licence

Apache-2.0. Voir [LICENSE](LICENSE). Références du protocole : [docs/protocol/ds-protocol-2026.md](docs/protocol/ds-protocol-2026.md). Sans affiliation avec FIRST ni Apple.
