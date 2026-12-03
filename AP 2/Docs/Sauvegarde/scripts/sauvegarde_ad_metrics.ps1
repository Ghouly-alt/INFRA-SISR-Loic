# =============================================================================
# sauvegarde_ad_metrics.ps1 - État de la Sauvegarde Windows Server pour Prometheus
# Emplacement  : C:\Scripts\sauvegarde_ad_metrics.ps1  (sur AD-DC, droits : Administrateurs + SYSTEM)
# Planification: tâche planifiée « Prometheus - sauvegarde AD », SYSTEM, toutes les 15 min
# Sortie       : C:\Program Files\windows_exporter\textfile_inputs\sauvegarde.prom
#                (lu par le collecteur textfile de windows_exporter, port 9182)
#
# Même métrique que sur les VM Linux (sauvegarde_derniere_reussite_timestamp_seconds) :
# une seule règle d'alerte Grafana couvre les trois machines.
# Fins de ligne LF, saut de ligne final, UTF-8 sans BOM, écriture dans un .tmp puis
# renommage (le collecteur ne lit que les .prom). En cas d'erreur, l'ancien fichier
# est conservé : la date de la dernière réussite vieillit et l'alerte finit par le voir.
# =============================================================================

$ErrorActionPreference = 'Stop'

$dossier = 'C:\Program Files\windows_exporter\textfile_inputs'
$sortie  = Join-Path $dossier 'sauvegarde.prom'
$tmp     = "$sortie.tmp"

$s = Get-WBSummary

# LastSuccessfulBackupTime = heure de DÉBUT de la dernière sauvegarde réussie (0 si aucune).
$derniere = 0
if ($s.LastSuccessfulBackupTime -and $s.LastSuccessfulBackupTime.Year -gt 2000) {
    $derniere = ([DateTimeOffset]$s.LastSuccessfulBackupTime).ToUnixTimeSeconds()
}
$enCours = [int]($s.CurrentOperationStatus -eq 'BackupInProgress')

$lignes = @(
    '# HELP sauvegarde_derniere_reussite_timestamp_seconds Début de la dernière sauvegarde réussie de l''état du système (epoch, 0 si aucune).'
    '# TYPE sauvegarde_derniere_reussite_timestamp_seconds gauge'
    "sauvegarde_derniere_reussite_timestamp_seconds $derniere"
    '# HELP sauvegarde_dernier_resultat Code HRESULT de la dernière sauvegarde (0 = réussie).'
    '# TYPE sauvegarde_dernier_resultat gauge'
    "sauvegarde_dernier_resultat $([int64]$s.LastBackupResultHR)"
    '# HELP sauvegarde_en_cours 1 si une sauvegarde est en cours.'
    '# TYPE sauvegarde_en_cours gauge'
    "sauvegarde_en_cours $enCours"
)

[IO.File]::WriteAllText($tmp, ($lignes -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
Move-Item -Force $tmp $sortie
