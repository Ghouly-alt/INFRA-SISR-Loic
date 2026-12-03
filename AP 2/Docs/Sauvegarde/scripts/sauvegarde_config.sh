#!/bin/bash
# Archive les fichiers de configuration listés dans /etc/sauvegarde/liste.txt
# et publie la date de la dernière réussite pour Prometheus.
set -euo pipefail

PARTAGE="/mnt/sauvegarde-linux"
MACHINE=$(hostname -s)
DATE=$(date +%Y-%m-%d_%H-%M)
DEST="$PARTAGE/$MACHINE"
LISTE="/etc/sauvegarde/liste.txt"
CONSERVATION_JOURS=14
METRIQUE="/var/lib/prometheus/node-exporter/sauvegarde.prom"

# Le partage doit être monté en CIFS : sinon l'archive serait écrite sur le
# disque local de la VM. ls déclenche le montage automatique (x-systemd.automount).
ls "$PARTAGE" > /dev/null
if ! findmnt -t cifs "$PARTAGE" > /dev/null; then
    echo "Partage $PARTAGE non monté : TrueNAS injoignable ?" >&2
    exit 1
fi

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
