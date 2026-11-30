#!/bin/bash
# Archive les fichiers de configuration listés dans /etc/sauvegarde/liste.txt
# et publie la date de la dernière réussite pour Prometheus.
set -euo pipefail

MACHINE=$(hostname -s)
DATE=$(date +%Y-%m-%d_%H-%M)
DEST="/mnt/sauvegarde-linux/$MACHINE"
LISTE="/etc/sauvegarde/liste.txt"
CONSERVATION_JOURS=14
METRIQUE="/var/lib/prometheus/node-exporter/sauvegarde.prom"

mkdir -p "$DEST"
ARCHIVE="$DEST/config_$DATE.tar.gz"

# Code 1 de tar = un fichier a changé pendant la lecture (ex. grafana.db) : toléré.
# Code 2 = erreur grave (fichier absent, partage inaccessible) : le script s'arrête.
tar -czf "$ARCHIVE" --files-from="$LISTE" || [ $? -eq 1 ]
tar -tzf "$ARCHIVE" > /dev/null # vérifie que l'archive est lisible

find "$DEST" -name 'config_*.tar.gz' -mtime +"$CONSERVATION_JOURS" -delete

# Écriture dans un fichier temporaire puis renommage, pour que node_exporter
# ne lise jamais un fichier à moitié écrit.
echo "sauvegarde_derniere_reussite_timestamp_seconds $(date +%s)" > "$METRIQUE.tmp"
mv "$METRIQUE.tmp" "$METRIQUE"
