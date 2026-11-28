# bash-tools

Un registre unique pour les outils Bash personnels. Le dépôt Git reste à la
racine. Chaque outil est autonome et expose ses commandes sous forme de
fichiers séparés.

## Utilisation

```bash
./bash-tools.sh killport 8000
./bash-tools.sh mariadb dbs
./bash-tools.sh webdeploy relay profile.json
./bash-tools.sh --help
./bash-tools.sh mariadb --help
```

La forme courte lance `commands/main.sh` et transmet tous les arguments :
`bash-tools.sh killport 8000`. Si le premier argument après l’outil correspond
à un fichier de commande, le registre lance cette commande. Chaque outil a
aussi un lanceur direct, par exemple `killport/killport.exec.sh 8000`.

Les helps généraux et par outil affichent les descriptions et commandes en
couleur dans un terminal. `NO_COLOR=1` ou `CLICOLOR=0` désactive les couleurs.

## Structure

```text
_base/bashtools.sh                 couleurs, aide, métadonnées et dispatch
bash-tools.sh                      entrée du registre
<tool>/
  <tool>.exec.sh                   metadata du tool + lanceur, charge _base
  commands/<command>.sh            point d’entrée de commande
  tests/                           tests propres au tool
  dependencies/                    listes de commandes d’installation
```

`main.sh` est la commande par défaut. Les IDs sont les noms des dossiers et
des fichiers de commande. Ils sont en minuscules, sans espaces, et utilisent
des tirets pour séparer les mots. Chaque commande a son propre fichier `.sh`.
Les métadonnées sont des commentaires Bash, lus sans évaluer le script :

```bash
#@name: Kill Port
#@description: Find and stop processes listening on a port.
#@meta: category=system
#@meta: system-impact=high
```

Les scripts de commande utilisent la même syntaxe, généralement avec
`#@description: ...`. Une clé peut utiliser `:` ou `=`; les clés répétées
comme `#@meta:` sont conservées et affichées dans l’aide de l’outil.

## Dépendances

Les fichiers `dependencies/<tool>.dependencies.<language>.txt` contiennent des
commandes d’installation, une commande par ligne. Ce sont des notes à lire et
exécuter explicitement : le registre ne les lance pas. Les dépendances
installables dans l’espace utilisateur sont préférées quand elles conviennent.

Les listes actuelles sont écrites pour Debian/Ubuntu. Pour un autre système,
ajouter un suffixe de plateforme, par exemple
`killport.dependencies.bash.arch.txt`; garder les variantes Bash valides et
les séparer par plateforme. Les commandes Python, Rust ou autres utilisent le
nom du langage correspondant dans le fichier.

## Outils enregistrés

`bash-tools.sh --help` lit les noms et descriptions depuis chaque lanceur.
`bash-tools.sh <tool> --help` affiche les métadonnées du tool et les
descriptions trouvées dans les commentaires des commandes.
