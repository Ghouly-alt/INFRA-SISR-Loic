# Sauvegarde et PRA - AP 2 GSBLOLO

Je présente ici la mise en place de la sauvegarde de mon infrastructure, avec mes propres captures d'écran. Le cahier des charges complet (objectifs RPO / RTO, architecture, scénarios de PRA) est dans le [README de l'AP 2](../../README.md).

> **Prérequis :** TrueNAS (VM 803, 10.2.121.14) est installé, relié à l'annuaire et partage déjà les dossiers des services (voir la documentation [TrueNAS](../../../Structure%20du%20r%C3%A9seau/Docs/TrueNAS/TrueNAS.md)).
>
> **Date de réalisation :** 27/11/2026 (étapes 1 à 3), 29/11/2026 (étape 4), 30/11/2026 (étape 5), 03/12/2026 (vérifications, corrections et étape 6)
> **État :** étapes 1 à 6 terminées et testées.

---

## Sommaire

1. [Étape 1 : pool Sauvegardes, compte de service et partages](#1-étape-1--pool-sauvegardes-compte-de-service-et-partages)
2. [Dépannage : erreurs rencontrées](#2-dépannage--erreurs-rencontrées)
3. [Étape 2 : snapshots des partages et Versions précédentes](#3-étape-2--snapshots-des-partages-et-versions-précédentes)
4. [Étape 3 : réplication vers le pool Sauvegardes](#4-étape-3--réplication-vers-le-pool-sauvegardes)
5. [Étape 4 : corbeille AD et sauvegarde de l'état du système](#5-étape-4--corbeille-ad-et-sauvegarde-de-létat-du-système)
6. [Étape 5 : sauvegarde des configurations Linux](#6-étape-5--sauvegarde-des-configurations-linux)
7. [Vérifications du 03/12/2026](#7-vérifications-du-03122026)
8. [Étape 6 : supervision des sauvegardes](#8-étape-6--supervision-des-sauvegardes)

---

## 1. Étape 1 : pool Sauvegardes, compte de service et partages

L'objectif est d'avoir un **second disque**, séparé de celui des données des services, pour y déposer les sauvegardes. Seul un compte de service dédié et les administrateurs du domaine peuvent y accéder.

### 1.1 Ajouter un disque à la VM TrueNAS

Depuis le shell du nœud Proxmox, j'ai ajouté un troisième disque de **50 Gio** à la VM 803, avec un numéro de série. Sans numéro de série, TrueNAS refuse de créer le pool (erreur déjà rencontrée pour le pool `Stockage`).

```bash
qm set 803 --scsi2 Raid5-VMs:50,iothread=1,serial=TRUENAS0003
```

Dans **Storage > Disks**, TrueNAS voit le nouveau disque `sdc` avec le numéro de série `TRUENAS0003`.

![Disques de TrueNAS](images/01-disques.jpg)

| Disque | N° de série | Taille | Pool |
| --- | --- | --- | --- |
| sda | drive-scsi0 | 60 Gio | boot-pool (système) |
| sdb | TRUENAS0002 | 32 Gio | Stockage (données des services) |
| sdc | TRUENAS0003 | 50 Gio | **Sauvegardes** |

### 1.2 Créer le pool Sauvegardes

Dans **Storage > Create Pool**, j'ai créé le pool **Sauvegardes** sur `sdc`, en disque simple (un seul disque, sans redondance). Le tableau de bord indique 47,48 Gio utilisables, l'état **Online, no errors** et un scrub programmé le dimanche à 00:00.

![Pool Sauvegardes](images/02-pool-sauvegardes.jpg)

### 1.3 Créer le compte de service et le groupe

Sur AD-DC, j'ai créé le compte de service **svc-sauvegarde** et le groupe de sécurité **sauvegarde**, puis j'ai ajouté le compte au groupe. Ce compte sera utilisé par la sauvegarde de AD-DC (étape 4) et par les VM Linux (étape 5) pour écrire sur TrueNAS.

```powershell
New-ADUser -Name "svc-sauvegarde" -SamAccountName "svc-sauvegarde" -UserPrincipalName "svc-sauvegarde@gsblolo.local" -Description "Compte de service des sauvegardes" -AccountPassword (Read-Host -AsSecureString "Mot de passe de svc-sauvegarde") -Enabled $true -PasswordNeverExpires $true -CannotChangePassword $true
New-ADGroup -Name "sauvegarde" -GroupScope Global -GroupCategory Security -Path "OU=Groupes,OU=Services,DC=gsblolo,DC=local" -Description "Accès aux partages de sauvegarde"
Add-ADGroupMember -Identity "sauvegarde" -Members "svc-sauvegarde"
```

Le mot de passe du compte n'apparaît ni dans ce dépôt ni dans les scripts.

### 1.4 Créer les datasets

Dans le pool, j'ai créé les datasets `Sauvegardes/AD` (état du système de AD-DC) et `Sauvegardes/Linux` (configurations des VM Linux) avec le préréglage **SMB**.

Je n'ai **pas** créé `Sauvegardes/Services` : c'est la tâche de réplication de l'étape 3 qui le créera. Si le dataset existe déjà sans snapshots, TrueNAS refuse la réplication ou propose d'écraser son contenu.

### 1.5 Donner les droits

Dans **Datasets > Permissions > Edit** de chaque dataset, j'ai mis la même ACL :

| Entrée | Droit |
| --- | --- |
| `owner@` (root) | Full Control |
| `group@` (root) | Modify |
| `GSBLOLO\sauvegarde` | Full Control |
| `GSBLOLO\admins du domaine` | Full Control |

J'ai retiré les entrées trop larges que TrueNAS avait mises par défaut :
- `everyone@` (droit de traverser) sur `AD` ;
- `builtin_users` (Modify) sur `Linux`. Ce groupe contient **tous les utilisateurs du domaine** : n'importe quel employé aurait pu modifier ou supprimer les sauvegardes ;
- `builtin_administrators` sur `Linux`, remplacé par le groupe `admins du domaine`, pour avoir la même ACL sur les deux datasets.

![ACL du dataset AD](images/05-acl-ad.png) ![ACL du dataset Linux](images/06-acl-linux.png)

### 1.6 Créer les partages SMB

Dans **Shares > Windows (SMB) Shares**, j'ai créé les partages `sauvegarde-ad` (`/mnt/Sauvegardes/AD`) et `sauvegarde-linux` (`/mnt/Sauvegardes/Linux`). Le service SMB est **RUNNING** et TrueNAS a maintenant 10 partages : les 8 des services et les 2 de sauvegarde.

![Partages SMB](images/04-partages-smb.jpg)

### 1.7 Tests

Je fais les tests depuis **Client1** (VM 810), en invite de commandes. La commande `net use` permet de choisir le compte utilisé pour chaque connexion. Windows n'accepte qu'un seul compte à la fois vers un même serveur : je coupe donc toutes les connexions avec `net use * /delete /y` entre deux tests.

**Test 1 : le compte de service peut écrire.** Avec `svc-sauvegarde`, la connexion à `sauvegarde-ad` réussit et je crée le fichier `test-acces.txt`.

```
net use Z: \\10.2.121.14\sauvegarde-ad /user:GSBLOLO\svc-sauvegarde
echo test > Z:\test-acces.txt
dir Z:\
```

![Test avec svc-sauvegarde](images/07-test-svc-sauvegarde.png)

**Test 2 : un utilisateur de l'Accueil est refusé.** Avec `Y.braite`, membre du service Accueil, la commande `net use` réussit, mais la lecture (`dir`) répond **Accès refusé** sur les deux partages, et l'écriture (`echo`) aussi sur `sauvegarde-linux`. Avec TrueNAS, la connexion au partage n'est pas bloquée : ce sont les droits du dossier (ACL) qui sont vérifiés à chaque lecture ou écriture.

![Test Accueil sur sauvegarde-ad](images/08-test-accueil-ad.png)

![Test Accueil sur sauvegarde-linux](images/09-test-accueil-linux.png)

**Test 3 : les partages des services fonctionnent toujours.** Après la nouvelle jonction de TrueNAS au domaine (voir le [dépannage](#21-truenas-nest-plus-relié-à-lactive-directory)), je vérifie que les droits des services n'ont pas changé : `L.Bodet` (DSI) voit le dossier `Test_Truenas` de l'AP 1 dans `dsi`, et `rh` lui est refusé.

![Test des partages dsi et rh](images/10-test-dsi-rh.png)

| Test | Compte | Résultat attendu | Résultat obtenu |
| --- | --- | --- | --- |
| Écriture dans `sauvegarde-ad` | `svc-sauvegarde` | Autorisé | ✅ Autorisé |
| Lecture de `sauvegarde-ad` | `Y.braite` (Accueil) | Accès refusé | ✅ Accès refusé |
| Lecture et écriture dans `sauvegarde-linux` | `Y.braite` (Accueil) | Accès refusé | ✅ Accès refusé |
| Lecture de `dsi` | `L.Bodet` (DSI) | Autorisé | ✅ Autorisé |
| Lecture de `rh` | `L.Bodet` (DSI) | Accès refusé | ✅ Accès refusé |

---

## 2. Dépannage : erreurs rencontrées

### 2.1 TrueNAS n'est plus relié à l'Active Directory

**Constat (27/11/2026) :** en voulant donner les droits au groupe `sauvegarde`, les groupes du domaine n'étaient plus proposés. Dans **Credentials > Directory Services**, l'état était **FAULTED** avec le message :

```
Active Directory secrets file lacks an entry for this TrueNAS server.
```

Une alerte `SECRETS/MACHINE_PASSWORD/GSBLOLO` datait du **26/11/2026 à 09:54**. TrueNAS avait perdu le mot de passe de son compte machine dans le domaine.

**Conséquence :** le **service SMB était arrêté**. Plus aucun partage n'était accessible, y compris ceux des 8 services. Sans supervision de TrueNAS, la panne est passée inaperçue pendant une journée.

**Première tentative (échec) :** dans la configuration Active Directory, passer **Credential Type** de `Kerberos Principal` (le compte machine `TRUENAS$`, justement cassé) à `Kerberos User`, saisir le compte `Administrateur` et enregistrer. TrueNAS affichait de nouveau l'erreur `SECRETS/MACHINE_PASSWORD/GSBLOLO` : il se croyait toujours membre du domaine et ne relançait pas la jonction.

**Solution :**
1. Noter la configuration actuelle pour la ressaisir à l'identique :

   | Champ | Valeur |
   | --- | --- |
   | TrueNAS Hostname | `truenas` |
   | Domain Name | `GSBLOLO.LOCAL` |
   | Site Name | `Default-First-Site-Name` |
   | IDMAP | `RID`, domaine `GSBLOLO`, plage `100000001` à `200000000` |

   Les plages IDMAP doivent rester identiques. Sinon, les droits déjà posés sur les partages des services ne correspondraient plus aux bons comptes.
2. **Clear Config** : efface seulement la configuration AD de TrueNAS, sans rien toucher dans l'annuaire ni dans les données.
3. Reconfigurer l'Active Directory avec les valeurs notées et le compte `Administrateur` (Credential Type `Kerberos User`), puis enregistrer : TrueNAS rejoint le domaine.
4. Vérifier l'état **HEALTHY**, puis démarrer le service SMB dans **System > Services**. Le démarrage automatique était bien coché, mais le service était resté arrêté.

![Active Directory HEALTHY](images/03-ad-healthy.jpg)

Le test 3 (§ 1.7) confirme que les partages des services fonctionnent de nouveau avec les mêmes droits qu'avant.

**Leçon pour le PRA :** cette panne justifie d'ajouter TrueNAS à la supervision (état de l'annuaire et du service SMB), comme les alertes de sauvegarde prévues à l'étape 6.

### 2.2 Partage en double sur le dataset AD

Le dataset `Sauvegardes/AD` était partagé deux fois : sous le nom `sauvegarde-ad` et sous le nom `ad` (probablement créé par l'option de partage du préréglage SMB à la création du dataset). J'ai supprimé le partage `ad` (**Shares > SMB > Delete**). TrueNAS précise que seule la configuration du partage est supprimée, pas les données.

### 2.3 Erreurs pendant les tests

| Erreur | Cause | Correction |
| --- | --- | --- |
| `La syntaxe de la commande n'est pas correcte.` | J'avais tapé le nom entre chevrons : `/user:GSBLOLO\<Y.braite>`. Windows lit `<` et `>` comme des redirections. | Taper `/user:GSBLOLO\Y.braite` |
| `L'erreur système 85 s'est produite. Nom de périphérique local déjà utilisé.` | Le lecteur `Z:` était encore connecté au partage précédent (faute de frappe dans `net use * /delete /y`). | Couper les connexions avant chaque test |
| `net use` réussit pour un utilisateur de l'Accueil | Normal avec TrueNAS : la connexion au partage n'est pas bloquée, ce sont les ACL du dossier qui refusent l'accès. | Toujours tester avec `dir` et `echo`, pas seulement `net use` |

![Erreur de syntaxe avec les chevrons](images/11-erreur-chevrons.png)

---

## 3. Étape 2 : snapshots des partages et Versions précédentes

Un **snapshot ZFS** est une photo instantanée d'un dataset, en lecture seule. Il ne copie pas les données : il garde seulement les blocs modifiés ou supprimés après sa création, donc il prend très peu de place. Il permet de retrouver un fichier tel qu'il était à l'heure du snapshot.

**Intérêt contre les rançongiciels :** un poste infecté peut chiffrer les fichiers d'un partage, mais il ne peut pas modifier ni supprimer les snapshots, qui ne sont gérés que depuis TrueNAS.

### 3.1 Tâches de snapshots périodiques

Dans **Data Protection > Periodic Snapshot Tasks > Add**, j'ai créé deux tâches sur `Stockage/Services`, en **récursif** pour inclure les 8 datasets des services :

| Tâche | Nom des snapshots | Planification (cron) | Conservation | Snapshots vides |
| --- | --- | --- | --- | --- |
| Horaire | `horaire-%Y-%m-%d_%H-%M` | `0 8-19 * * mon-fri` : toutes les heures de 8 h à 19 h, du lundi au vendredi | 2 jours | Non |
| Quotidienne | `quotidien-%Y-%m-%d_%H-%M` | `0 20 * * *` : tous les jours à 20 h | 14 jours | Oui |

Mes choix :
- **Deux noms différents** : TrueNAS supprime les snapshots expirés d'après le nom de la tâche. Avec le même nom (`auto-...` par défaut), une tâche pourrait supprimer les snapshots de l'autre.
- **Pas de snapshot horaire vide** : si personne n'a rien modifié dans l'heure, le snapshot n'apporterait rien.
- **Un snapshot quotidien même vide** : la réplication de l'étape 3 s'appuiera sur ces snapshots quotidiens.
- **Plages horaires** : les heures de bureau suffisent pour les snapshots horaires. Le RPO visé pour les fichiers est donc d'1 h en journée.

![Tâche horaire](images/12-tache-horaire.jpg)

![Tâche quotidienne](images/13-tache-quotidienne.jpg)

Les deux tâches apparaissent dans la liste, à l'état **PENDING** en attendant leur première exécution.

![Liste des tâches de snapshots](images/14-taches-snapshots.jpg)

### 3.2 Premier snapshot manuel

Pour tester sans attendre l'heure suivante, j'ai pris un snapshot manuel récursif depuis **Datasets > Stockage/Services > Take Snapshot** (case **Recursive** cochée). Le snapshot `manual-2026-11-27_14-22` est créé sur les 9 datasets.

![Snapshot manuel](images/15-snapshot-manuel.jpg)

### 3.3 Versions précédentes sous Windows

Dans TrueNAS 25.10, le formulaire des partages SMB (objectif **Default Share**) n'a plus d'option « Shadow Copies » : les snapshots ZFS sont proposés directement à Windows comme **Versions précédentes**. Je n'ai donc rien modifié sur les partages.

### 3.4 Test de restauration

Depuis Client1, connecté avec `L.Bodet` (DSI) :

1. Dans `\\10.2.121.14\dsi`, clic droit sur le dossier `Test_Truenas`, puis **Propriétés > Versions précédentes** : la version du snapshot de 14:22 apparaît.

   ![Versions précédentes de Test_Truenas](images/16-versions-precedentes.png)

2. Je supprime le dossier `Test_Truenas`.
3. Clic droit dans le vide à la racine de `dsi`, **Propriétés > Versions précédentes**, je sélectionne la version de 14:22 puis **Ouvrir** : le snapshot s'ouvre en lecture seule et `Test_Truenas` y est encore.

   ![Snapshot ouvert](images/17-snapshot-ouvert.png)

4. Je copie `Test_Truenas` depuis le snapshot et je le colle dans `dsi` : le dossier est revenu, avec sa date d'origine (29/10/2026).

   ![Dossier restauré](images/18-dossier-restaure.png)

L'utilisateur restaure lui-même son dossier, en moins de 5 minutes et sans intervention de la DSI. C'est le scénario **S2** du PRA, que je rejouerai avec la Comptabilité.

> Le bouton **Restaurer** remet tout le dossier sélectionné à l'état du snapshot, y compris en effaçant les modifications faites depuis. Pour un seul fichier, **Ouvrir** puis copier-coller est plus sûr.

| Test | Résultat attendu | Résultat obtenu |
| --- | --- | --- |
| Tâches de snapshots créées | 2 tâches activées sur `Stockage/Services` | ✅ |
| Snapshot récursif | Un snapshot par dataset des services | ✅ 9 snapshots |
| Onglet **Versions précédentes** | Le snapshot de 14:22 apparaît | ✅ |
| Restauration d'un dossier supprimé | Dossier récupéré par l'utilisateur | ✅ |
| Snapshot horaire automatique | Un snapshot par heure de 8 h à 19 h en semaine (si des fichiers ont changé) | ⏳ à vérifier le prochain jour ouvré |

### 3.5 Erreur rencontrée : accès refusé à `dsi` depuis l'Explorateur

En ouvrant `\\10.2.121.14\dsi` dans l'Explorateur avec la session `L.Bodet`, Windows a refusé l'accès, alors que `L.Bodet` a bien les droits.

![Accès refusé à dsi](images/19-erreur-acces-dsi.png)

**Cause :** Windows n'ouvre qu'**une seule session SMB par serveur**. La dernière commande des tests de l'étape 1 avait connecté `sauvegarde-ad` avec le compte `Y.braite` (Accueil). Windows réutilisait cette session pour tout `10.2.121.14`, et `Y.braite` n'a pas accès à `dsi`. `whoami` (`gsblolo\l.bodet`) et `cmdkey /list` (aucun identifiant enregistré pour TrueNAS) ne montraient rien d'anormal.

**Correction :** couper toutes les connexions (`net use * /delete /y`), vider les tickets Kerberos (`klist purge`) et fermer toutes les fenêtres de l'Explorateur, puis rouvrir le partage.

---

## 4. Étape 3 : réplication vers le pool Sauvegardes

Les snapshots de l'étape 2 sont sur le **même disque** que les données. Si le disque du pool `Stockage` tombe en panne, les fichiers et leurs snapshots sont perdus ensemble. La réplication copie chaque soir les données et leurs snapshots sur le **second disque** (pool `Sauvegardes`).

La réplication ZFS envoie des snapshots : la première fois, elle copie tout ; ensuite, elle n'envoie que les blocs modifiés depuis le snapshot précédent (réplication **incrémentale**).

### 4.1 Créer la tâche de réplication

Dans **Data Protection > Replication Tasks > Add**, j'ai choisi **Advanced Replication Creation** pour régler chaque option :

| Option | Valeur | Raison |
| --- | --- | --- |
| Name | `replication-services` | |
| Transport | `LOCAL` | Source et destination sont sur le même TrueNAS : pas besoin de SSH |
| Source | `Stockage/Services`, **Recursive** | Inclut les 8 datasets des services |
| Destination | `Sauvegardes/Services` | Créé par la tâche à la première exécution |
| Destination Dataset Read-only Policy | `SET` | La copie est mise en lecture seule : personne ne peut la modifier par erreur |
| Periodic Snapshot Tasks | la tâche `quotidien-%Y-%m-%d_%H-%M` | Seuls les snapshots quotidiens sont répliqués (les horaires restent sur le pool `Stockage`) |
| Snapshot Retention Policy | `Custom`, 30 jours | La copie garde un historique plus long que la source (14 jours) |
| Run Automatically | coché | La réplication démarre juste après le snapshot quotidien de 20 h |

![Source et destination](images/20-replication-source-destination.jpg)

![Conservation et tâche de snapshots](images/21-replication-retention.jpg)

![Déclenchement automatique](images/22-replication-planification.jpg)

### 4.2 Premier lancement

Pour tester sans attendre 20 h, j'ai pris un snapshot récursif avec le format de nom de la tâche quotidienne (**Take Snapshot > Naming Schema** `quotidien-%Y-%m-%d_%H-%M`) : `quotidien-2026-11-27_14-44`. J'ai ensuite lancé la tâche avec **Run Now**. Elle est passée à l'état **SUCCESS**.

![Réplication réussie](images/24-replication-success.jpg)

### 4.3 Vérifications

- Le dataset `Sauvegardes/Services` contient les 8 datasets des services, avec les mêmes tailles que sur `Stockage` (par exemple 120 Kio pour `DSI`).
- Chaque dataset répliqué a reçu le snapshot `quotidien-2026-11-27_14-44`. Le snapshot `manual-...` de l'étape 2 n'est pas répliqué, car il ne correspond pas au format de nom de la tâche quotidienne.
- La copie est en **lecture seule** : TrueNAS affiche *« Permissions cannot be modified on a read-only dataset »* sur `Sauvegardes/Services`.
- La copie n'est **pas partagée** en SMB : aucun utilisateur ni aucun poste infecté ne peut y accéder.

![Copie dans le pool Sauvegardes](images/25-replica-sauvegardes.jpg)

| Test | Résultat attendu | Résultat obtenu |
| --- | --- | --- |
| Réplication vers `Sauvegardes/Services` | Tâche en état **Finished**, données identiques | ✅ **SUCCESS**, 9 datasets et 9 snapshots, mêmes tailles |
| Copie en lecture seule | `readonly=on` sur la destination | ✅ |
| Réplication automatique à 20 h | Nouveau snapshot `quotidien-...` sur `Sauvegardes/Services` chaque soir | ⏳ à vérifier le 28/11/2026 |

La restauration complète depuis cette copie (perte du disque du pool `Stockage`) sera testée avec le scénario **S7** du PRA.

### 4.4 Erreur rencontrée : chemin au lieu du nom de dataset

À la première tentative, j'avais saisi les chemins `/mnt/Stockage/Services` et `/mnt/Sauvegardes/Services`. TrueNAS a refusé l'enregistrement :

```
Symlink-unsafe method called with absolute path(s): /mnt/Stockage/Services, Stockage/Services
```

![Erreur de chemin absolu](images/23-erreur-chemin-absolu.jpg)

**Cause :** pour une réplication, TrueNAS attend des **noms de datasets ZFS** (`Stockage/Services`), pas des chemins de montage (`/mnt/...`). **Correction :** saisir `Stockage/Services` et `Sauvegardes/Services`, ou choisir les datasets dans l'arborescence sous le champ.

---

## 5. Étape 4 : corbeille AD et sauvegarde de l'état du système

L'annuaire est protégé à deux niveaux :
- la **corbeille AD** permet de récupérer un objet supprimé par erreur (compte, groupe, OU) en quelques minutes, sans restaurer de sauvegarde ;
- la **sauvegarde de l'état du système** de AD-DC (base AD, SYSVOL, DNS, registre) permet de restaurer le contrôleur de domaine entier s'il est corrompu.

Je sauvegarde AD-DC, qui porte les rôles FSMO. DC-SECONDAIRE est une réplique : il n'a pas besoin d'une sauvegarde séparée pour ce projet.

### 5.1 Activer la corbeille AD

La corbeille exige un niveau fonctionnel de forêt **Windows2008R2Forest** ou plus récent. Ma forêt est en **Windows2016Forest**.

```powershell
Get-ADForest | Select-Object ForestMode
Enable-ADOptionalFeature -Identity 'Recycle Bin Feature' -Scope ForestOrConfigurationSet -Target 'gsblolo.local'
Get-ADOptionalFeature -Filter 'Name -like "Recycle*"' | Select-Object Name, EnabledScopes
```

> ⚠️ L'activation de la corbeille est **irréversible** : on ne peut plus la désactiver ensuite. Elle est sans danger pour le domaine et recommandée par Microsoft.

`EnabledScopes` n'est plus vide : la corbeille est active. Elle sera testée avec le scénario **S1** du PRA (suppression de l'OU `Test-PRA`).

### 5.2 Installer la Sauvegarde Windows Server

```powershell
Install-WindowsFeature Windows-Server-Backup
```

### 5.3 Droits du compte svc-sauvegarde

À la première tentative, `Set-WBPolicy` a échoué, et `Start-WBBackup` aussi, par conséquence : aucune stratégie n'était enregistrée (`Get-WBPolicy` vide).

**Cause :** une sauvegarde planifiée vers un partage réseau s'exécute sous le compte fourni, ici `svc-sauvegarde`. Windows exige que ce compte soit membre des **Administrateurs** ou des **Opérateurs de sauvegarde** de la machine. Sur un contrôleur de domaine, il n'y a pas de groupes locaux : ce sont les groupes **Builtin** du domaine qui comptent.

**Correction :** j'ai ajouté `svc-sauvegarde` au groupe **Opérateurs de sauvegarde**, qui suffit, plutôt qu'aux Administrateurs. J'utilise le SID du groupe (`S-1-5-32-551`), qui est le même quelle que soit la langue de Windows :

```powershell
Add-ADGroupMember -Identity 'S-1-5-32-551' -Members 'svc-sauvegarde'
```

> ⚠️ **Sécurité :** les Opérateurs de sauvegarde ont des droits forts sur un contrôleur de domaine. Ils peuvent lire tous les fichiers pour les sauvegarder, ouvrir une session sur le DC et l'arrêter. C'est le minimum exigé par la Sauvegarde Windows. Le mot de passe de `svc-sauvegarde` est long, connu de moi seul, et ce compte ne sert jamais à se connecter (voir les [limites](../../README.md#8-limites-et-améliorations)).

### 5.4 Planifier la sauvegarde

La stratégie sauvegarde l'état du système chaque soir à **21 h** vers `\\10.2.121.14\sauvegarde-ad`, avec le compte `svc-sauvegarde` (`Get-Credential` ouvre une fenêtre pour saisir son mot de passe) :

```powershell
$policy = New-WBPolicy
Add-WBSystemState -Policy $policy
$cred = Get-Credential 'GSBLOLO\svc-sauvegarde'
$target = New-WBBackupTarget -NetworkPath '\\10.2.121.14\sauvegarde-ad' -Credential $cred
Add-WBBackupTarget -Policy $policy -Target $target
Set-WBSchedule -Policy $policy -Schedule 21:00
Set-WBPolicy -Policy $policy
```

`Get-WBPolicy` affiche ensuite `SystemState : True`, la cible `\\10.2.121.14\sauvegarde-ad` et l'horaire 21:00.

**Sauvegarde copie ou complète :** la stratégie utilise l'option par défaut `VssCopyBackup` (sauvegarde « copie »). J'avais prévu de la passer en `VssFullBackup`, en pensant qu'une sauvegarde copie n'était pas enregistrée par l'Active Directory (événement **2089**). La vérification du 03/12 montre le contraire : `repadmin /showbackup` affiche bien la sauvegarde du 29/11, faite en mode copie. Je garde donc `VssCopyBackup` (détails au [§ 7.3](#73-sauvegarde-de-ad-dc)).

```powershell
Get-WBVssBackupOptions -Policy (Get-WBPolicy)
repadmin /showbackup
```

> Une stratégie relue avec `Get-WBPolicy -Editable` ne contient pas le mot de passe de `svc-sauvegarde` : `Set-WBPolicy` la refuse. Pour changer une option, il faut recréer toute la stratégie avec les commandes ci-dessus.

### 5.5 Première sauvegarde

La première sauvegarde est longue à démarrer. Windows liste d'abord tous les fichiers de l'état du système : plus de 180 000, car le magasin de composants `C:\Windows\WinSxS` y est inclus, en plus de l'AD, de SYSVOL et du registre. Il prépare ensuite le cliché VSS et crée le fichier `.vhdx` sur TrueNAS. Le pourcentage reste donc un moment à 0 %.

La sauvegarde planifiée du **29/11/2026** a duré **2 h 05** (21:00 à 23:05) et s'est terminée sans erreur (`JobState : Completed`, `HResult : 0`) :

```powershell
Get-WBJob -Previous 1
Get-WBSummary
```

![Résultat de la dernière sauvegarde](images/26-wbjob.png)

![Résumé des sauvegardes](images/27-wbsummary.png)

`Get-WBSummary` montre une seule version (`NumberOfVersions : 1`) : sur un partage réseau, Windows ne garde que la dernière sauvegarde et écrase la précédente. L'historique est donc assuré par des snapshots ZFS sur TrueNAS (§ 5.6).

### 5.6 Snapshots de Sauvegardes/AD

**Taille d'une sauvegarde.** Mesurée depuis AD-DC à travers le partage, la sauvegarde fait **16,14 Gio** :

```powershell
"{0:N2} Gio" -f ((Get-ChildItem \\10.2.121.14\sauvegarde-ad -Recurse -File -Force | Measure-Object Length -Sum).Sum / 1GB)
```

Sur TrueNAS, grâce à la compression ZFS, le dataset `Sauvegardes/AD` n'occupe que **9,81 Gio**. Il reste **37,67 Gio** libres dans le pool `Sauvegardes`.

![Espace occupé par Sauvegardes/AD](images/29-taille-sauvegarde-ad.png)

**Choix de la conservation.** Chaque soir, Windows réécrit une copie **complète** de la sauvegarde. Un snapshot garde donc une sauvegarde entière, et pas seulement quelques blocs modifiés comme pour les partages des services. Pendant la sauvegarde de 21 h, la nouvelle copie s'ajoute à celles gardées par les snapshots :

| Conservation | Place nécessaire (environ 10 Gio par copie) | Possible avec 47 Gio ? |
| --- | --- | --- |
| 1 jour | 2 copies, environ 20 Gio | ✅ marge d'environ 18 Gio |
| 7 jours (prévu au cahier des charges) | 8 copies, environ 80 Gio | ❌ |

J'ai donc choisi une conservation de **1 jour** au lieu des 7 jours prévus : je peux toujours revenir à la sauvegarde de la veille. Garder plus de versions demanderait d'agrandir le disque `TRUENAS0003` (environ 10 Gio par jour de conservation en plus).

**Tâche de snapshots.** Dans **Data Protection > Periodic Snapshot Tasks > Add** :

| Champ | Valeur | Raison |
| --- | --- | --- |
| Dataset | `Sauvegardes/AD` | |
| Recursive | non | Le dataset n'a pas d'enfants |
| Snapshot Lifetime | 1 jour | Voir le calcul ci-dessus |
| Naming Schema | `auto-%Y-%m-%d_%H-%M` | Seule tâche sur ce dataset : pas de conflit de noms |
| Planification (cron) | `0 1 * * *` : tous les jours à 1 h | Après la fin de la sauvegarde de 21 h (2 h 05 la première fois), avec de la marge |
| Allow Taking Empty Snapshots | oui | Un snapshot chaque nuit, même si la sauvegarde n'a rien écrit |

À chaque exécution, TrueNAS supprime le snapshot de la veille. Il en reste donc un seul, qui contient encore la copie précédente pendant la sauvegarde de 21 h : si celle-ci échoue en cours d'écriture, la sauvegarde de la veille reste restaurable.

![Tâche de snapshots de Sauvegardes/AD](images/30-tache-snapshots-ad.png)

### 5.7 Tests

| Test | Résultat attendu | Résultat obtenu |
| --- | --- | --- |
| Corbeille AD | `EnabledScopes` non vide | ✅ |
| Sauvegarde Windows Server installée | `Success : True` | ✅ |
| Stratégie enregistrée | `SystemState : True`, cible `sauvegarde-ad`, 21:00 | ✅ |
| Sauvegarde de l'état du système | `JobState : Completed`, `HResult : 0` | ✅ 29/11/2026, 21:00 à 23:05 |
| Sauvegarde enregistrée par l'AD | Date récente dans `repadmin /showbackup` | ✅ 29/11/2026 23:05:15, en `VssCopyBackup` (§ 7.3) |
| Snapshot de `Sauvegardes/AD` | Un snapshot `auto-..._01-00` chaque nuit | ⏳ jamais lancé, labo éteint à 1 h du 01 au 03/12 (§ 7.3) ; à vérifier le 04/12/2026 |

### 5.8 Dépannage : interface de TrueNAS inaccessible

Pour relever la taille de la sauvegarde, je n'arrivais plus à ouvrir l'interface web de TrueNAS depuis mon PC. Depuis AD-DC, TrueNAS répondait pourtant sur les ports 443 (HTTPS), 80 (HTTP) et 445 (SMB) :

```powershell
Test-NetConnection 10.2.121.14 -Port 443
```

![TrueNAS joignable depuis AD-DC](images/28-truenas-joignable-depuis-ad.png)

**Cause :** TrueNAS fonctionnait. C'est mon PC Windows qui est sur un autre réseau, sans route vers `10.2.121.0/24` (même cause que dans l'[AP 1](../../../AP%201/Supervision/Supervision.md#122-pc-windows-sans-route-vers-le-réseau-du-labo)). **Correction :** ouvrir l'interface depuis une machine du labo (`https://10.2.121.14`). Le certificat est auto-signé : il faut accepter l'avertissement du navigateur.

TrueNAS ferme aussi la session après quelques minutes d'inactivité. Pour les tests, le délai peut être allongé dans **System > Advanced Settings > Access > Session Timeout** (en secondes, par exemple `3600` pour une heure).

---

## 6. Étape 5 : sauvegarde des configurations Linux

Sur **SUPERVISION** (10.2.121.15) et **Client-Linux-Debian** (10.2.121.12), un script archive chaque nuit les fichiers de configuration vers le partage `\\10.2.121.14\sauvegarde-linux`. En cas de perte d'une VM, je réinstalle Debian et les paquets, puis je restaure l'archive (scénario **S6** du PRA). Seules les configurations sont sauvegardées : le reste se réinstalle.

| Fichier du dépôt | Emplacement sur les VM |
| --- | --- |
| [`scripts/sauvegarde_config.sh`](scripts/sauvegarde_config.sh) | `/usr/local/bin/sauvegarde_config.sh` |
| [`systemd/sauvegarde-config.service`](systemd/sauvegarde-config.service) | `/etc/systemd/system/sauvegarde-config.service` |
| [`systemd/sauvegarde-config.timer`](systemd/sauvegarde-config.timer) | `/etc/systemd/system/sauvegarde-config.timer` |
| [`scripts/liste-supervision.txt`](scripts/liste-supervision.txt) | `/etc/sauvegarde/liste.txt` sur SUPERVISION |
| [`scripts/liste-client-linux-debian.txt`](scripts/liste-client-linux-debian.txt) | `/etc/sauvegarde/liste.txt` sur Client-Linux-Debian |

Toutes les commandes sont lancées en `root`.

### 6.1 Se connecter en root

Sur Debian, SSH refuse par défaut la connexion de `root` par mot de passe (`PermitRootLogin prohibit-password`) : même le bon mot de passe donne `Permission denied`.

![Connexion SSH de root refusée](images/31-ssh-root-refuse.png)

Je me connecte donc avec mon compte utilisateur, puis je passe `root` avec `su -`, qui demande le mot de passe de `root` :

```bash
ssh supervison1@10.2.121.15
su -
```

Je n'ai **pas** activé `PermitRootLogin yes` : autoriser `root` en SSH par mot de passe affaiblirait la sécurité de la VM.

### 6.2 Monter le partage de sauvegarde

```bash
apt update && apt install -y cifs-utils
mkdir -p /mnt/sauvegarde-linux /etc/sauvegarde
nano /root/.smb-sauvegarde
chmod 600 /root/.smb-sauvegarde
```

Le fichier `/root/.smb-sauvegarde` contient les identifiants de `svc-sauvegarde`. Le mot de passe n'apparaît jamais dans le script ni dans ce dépôt :

```
username=svc-sauvegarde
password=...
domain=GSBLOLO
```

Montage dans `/etc/fstab` :

```bash
echo '//10.2.121.14/sauvegarde-linux /mnt/sauvegarde-linux cifs credentials=/root/.smb-sauvegarde,vers=3.0,noauto,x-systemd.automount,file_mode=0600,dir_mode=0700 0 0' >> /etc/fstab
systemctl daemon-reload
systemctl restart remote-fs.target
```

| Option | Rôle |
| --- | --- |
| `noauto,x-systemd.automount` | Le partage est monté au premier accès : la VM démarre même si TrueNAS est éteint |
| `file_mode=0600,dir_mode=0700` | Seul `root` peut lire les archives depuis la VM |
| `vers=3.0` | SMB 3, jamais l'ancien SMB 1 |

Test du montage et de l'écriture :

```bash
ls /mnt/sauvegarde-linux && findmnt /mnt/sauvegarde-linux
touch /mnt/sauvegarde-linux/test && rm /mnt/sauvegarde-linux/test && echo ECRITURE_OK
```

`findmnt` affiche deux lignes : le point de montage automatique (`autofs`), puis le partage monté (`cifs`).

![Montage du partage sur SUPERVISION](images/32-montage-supervision.png)

### 6.3 Liste des fichiers sauvegardés

| Machine | Fichiers sauvegardés |
| --- | --- |
| SUPERVISION | `/etc/prometheus/`, `/etc/default/prometheus`, `/etc/grafana/`, `/var/lib/grafana/grafana.db` (tableaux de bord) |
| Client-Linux-Debian | `/etc/clamav/`, le drop-in `clamav-daemon.socket.d/`, `clamonacc.service`, `scan-home-hebdo.service` et `.timer`, `clamav-exporter.service`, `scan_cvs.sh`, `clamav_metrics.sh`, la crontab de `root`, `/etc/NetworkManager/system-connections/` (IP fixe) |

Par rapport au cahier des charges :
- `scan-home-hebdo.*` est écrit en **deux lignes** (`.service` et `.timer`) : `tar --files-from` ne comprend pas les `*` et chercherait un fichier qui s'appelle vraiment `scan-home-hebdo.*` ;
- j'ai ajouté sur Client-Linux-Debian `clamav_metrics.sh`, la crontab de `root` (qui lance `scan_cvs.sh` et `clamav_metrics.sh`) et le drop-in du socket de clamd, mis en place dans l'[AP 1](../../../AP%201/Supervision/Supervision.md).

> ⚠️ L'archive de SUPERVISION contient `/etc/grafana/ldap.toml`, donc le mot de passe en clair du compte de service de Grafana. Elle est protégée par les droits du partage `sauvegarde-linux` (réservé à `svc-sauvegarde` et aux Admins du domaine) et par `file_mode=0600`.

### 6.4 Le script

Le script [`sauvegarde_config.sh`](scripts/sauvegarde_config.sh) :
1. vérifie que le partage de TrueNAS est bien monté (`findmnt -t cifs`), sinon il s'arrête en erreur (ajouté le 03/12, § 7.4) ;
2. crée l'archive `config_AAAA-MM-JJ_HH-MM.tar.gz` dans un dossier au nom de la machine (`hostname -s`) ;
3. vérifie qu'elle est lisible (`tar -tzf`) ;
4. supprime les archives de plus de 14 jours ;
5. écrit la date de la réussite dans `/var/lib/prometheus/node-exporter/sauvegarde.prom`, lu par le collecteur textfile de node_exporter (même mécanisme que `clamav_metrics.sh` dans l'AP 1).

Avec `set -euo pipefail`, le script s'arrête à la première erreur : la date de réussite n'est alors pas mise à jour, et l'alerte « Sauvegarde en retard » de l'étape 6 (§ 8) se déclenche.

**Un code de `tar` toléré :** `tar` renvoie le code **1** quand un fichier change pendant sa lecture. C'est possible pour `grafana.db` si Grafana écrit dedans au même moment. Sans tolérance, le script échouerait pour rien. Le code **2** (fichier absent, partage inaccessible) fait toujours échouer le script :

```bash
tar -czf "$ARCHIVE" --files-from="$LISTE" || [ $? -eq 1 ]
```

### 6.5 Lancement automatique

Le service [`sauvegarde-config.service`](systemd/sauvegarde-config.service) lance le script, et le timer [`sauvegarde-config.timer`](systemd/sauvegarde-config.timer) le déclenche chaque nuit à **2 h**. `Persistent=true` rattrape le lancement si la VM était éteinte à 2 h.

Si le script échoue, par exemple parce que TrueNAS n'est pas encore démarré, `Restart=on-failure` et `RestartSec=15min` le relancent toutes les 15 minutes jusqu'à la réussite. La première version du service utilisait `RequiresMountsFor=/mnt/sauvegarde-linux`, qui empêchait ce nouvel essai (§ 7.4).

```bash
systemctl daemon-reload
systemctl enable --now sauvegarde-config.timer
```

### 6.6 Tests

Je lance le service une fois à la main, puis je vérifie l'archive, la métrique et le timer :

```bash
systemctl start sauvegarde-config.service
systemctl status sauvegarde-config.service --no-pager
ls -lh /mnt/sauvegarde-linux/$(hostname -s)/
tar -tzf /mnt/sauvegarde-linux/$(hostname -s)/config_*.tar.gz
curl -s localhost:9100/metrics | grep ^sauvegarde
systemctl list-timers sauvegarde-config.timer --no-pager
```

**SUPERVISION :** archive de 279 Ko dans `Supervision/`.

![Sauvegarde de SUPERVISION](images/33-sauvegarde-supervision.png)

**Client-Linux-Debian :** archive de 5,6 Ko dans `debian/`, avec la configuration de ClamAV, les unités systemd, les scripts, la crontab et la connexion réseau.

![Sauvegarde de Client-Linux-Debian](images/38-sauvegarde-debian.png)

| Test | Résultat attendu | SUPERVISION | Client-Linux-Debian |
| --- | --- | --- | --- |
| Montage du partage et écriture | `cifs` monté, `ECRITURE_OK` | ✅ | ✅ |
| Lancement manuel du service | `status=0/SUCCESS` | ✅ | ✅ |
| Archive sur TrueNAS | Archive lisible, droits `-rw-------` | ✅ 279 Ko | ✅ 5,6 Ko |
| Métrique exposée par node_exporter | `sauvegarde_derniere_reussite_timestamp_seconds` | ✅ | ✅ |
| Timer activé | Prochain lancement à 2 h | ✅ | ✅ |
| Rattrapage au démarrage (`Persistent=true`) | Nouvelle archive | ❌ avant correction, ✅ après (§ 7.4) | ✅ 03/12/2026 11:24 |
| Lancement automatique de 2 h | Nouvelle archive chaque nuit | ⏳ labo éteint du 01 au 03/12, à vérifier le 04/12 | ⏳ à vérifier le 04/12 |

### 6.7 Dépannage : erreurs sur Client-Linux-Debian

Sur Client-Linux-Debian, j'avais créé les unités systemd sans faire le montage ni créer le script et la liste. Les erreurs se sont enchaînées :

| Erreur | Cause | Correction |
| --- | --- | --- |
| `status=203/EXEC` et `Failed to locate executable /usr/local/bin/sauvegarde_config.sh: No such file or directory` | Le script n'existait pas : systemd n'a rien pu lancer | Créer le script et le rendre exécutable (`chmod 750`) |
| `status=1/FAILURE`, archive de **0 octet** | `tar: /etc/sauvegarde/liste.txt : stat impossible` : la liste n'existait pas | Créer `/etc/sauvegarde/liste.txt` |
| Archive avec les droits `-rw-r--r--` au lieu de `-rw-------` | Pas de ligne dans `/etc/fstab` : le partage n'était pas monté et l'archive était écrite sur le disque local de la VM | Faire le montage (§ 6.2), puis supprimer le dossier local `/mnt/sauvegarde-linux/debian` |

![Erreur 203/EXEC](images/34-erreur-203-exec.png)

![Journal : script introuvable](images/35-erreur-script-absent.png)

![Archive vide](images/36-archive-vide.png)

![Journal : liste introuvable](images/37-erreur-liste-absente.png)

**Leçons :**
- `journalctl -u sauvegarde-config.service` donne la vraie cause d'un échec, que `systemctl status` ne montre pas toujours ;
- les droits de l'archive montrent où elle a été écrite : `-rw-------` sur le partage (`file_mode=0600`), `-rw-r--r--` sur le disque local ;
- il faut toujours tester le montage (§ 6.2) avant le script. Depuis le 03/12, le script vérifie lui-même que le partage est monté (`findmnt -t cifs`) et refuse d'écrire sur le disque local (§ 7.4).

---

## 7. Vérifications du 03/12/2026

Le 03/12, j'ai repris les tests restés en attente (⏳) aux étapes 2 à 5. Entre-temps, **tout le labo était resté éteint**, du 30/11 vers 23 h jusqu'au 03/12 vers 9 h. Cet arrêt exceptionnel a servi de test grandeur nature : que deviennent les tâches planifiées quand les serveurs sont éteints, puis redémarrent tous en même temps ?

### 7.1 Snapshots et réplication des partages des services

Dans le shell de TrueNAS (**System > Shell**) :

```bash
zfs list -t snapshot -d 1 -o name,creation,used Stockage/Services
zfs list -t snapshot -r -o name,creation Sauvegardes
```

![Snapshots de Stockage/Services](images/39-zfs-snapshots-stockage.png)

![Snapshots répliqués dans le pool Sauvegardes](images/40-zfs-snapshots-sauvegardes.png)

- Les snapshots quotidiens de 20 h existent pour les 27, 28, 29 et 30/11. **Ceux du 01 et du 02/12 manquent** : TrueNAS était éteint à 20 h, et il **ne rattrape pas** une tâche planifiée manquée.
- `Sauvegardes/Services` et ses 8 datasets ont reçu exactement les mêmes snapshots que la source : la réplication automatique a tourné chaque soir où TrueNAS était allumé.
- Aucun snapshot horaire n'a été pris : l'option « snapshots vides » est désactivée et aucun fichier n'a été modifié pendant les plages de la tâche. Ce test reste à faire en modifiant un fichier avant une heure pleine.

### 7.2 Corbeille AD : erreur FSMO après le démarrage du labo

En reprenant l'étape 4, j'ai relancé la commande d'activation de la corbeille. Elle a échoué :

```
Enable-ADOptionalFeature : L'appartenance du rôle FSMO n'a pas pu être vérifiée car la partition
du répertoire n'a pas été répliquée correctement avec au moins un partenaire de réplication
```

![Erreur FSMO](images/41-erreur-corbeille-fsmo.png)

**Diagnostic.** Les noms affichés par `repadmin` sont les noms Windows des DC, générés à l'installation : `WIN-7R1K589M5M9` est AD-DC et `WIN-2JIO9MBLD23` est DC-SECONDAIRE.

1. `repadmin /syncall /AdeP` réussit sur toutes les partitions, mais l'erreur persiste. L'option `P` (*push*) **envoie** les données de AD-DC vers DC-SECONDAIRE : elle ne teste que la réplication **sortante**.

   ![Réplication sortante](images/42-syncall-push-erreur-fsmo.png)

2. `netdom query fsmo` confirme que AD-DC porte les 5 rôles FSMO. `repadmin /showrepl` montre la réplication **entrante** : la partition **Schema** a échoué à **09:08:17** avec l'erreur **1908** (« Impossible de trouver un contrôleur de domaine pour ce domaine »). Sa dernière réussite date du 30/11 à 22:50.

   ![Rôles FSMO et réplication entrante](images/43-fsmo-showrepl.png)

**Cause.** Au démarrage du labo, AD-DC a démarré avant que DC-SECONDAIRE soit joignable. Sa première réplication entrante a échoué. Tant qu'un DC n'a pas réussi cette réplication avec au moins un partenaire depuis son démarrage, il refuse les opérations qui dépendent de ses rôles FSMO. L'activation de la corbeille dépend du rôle de maître d'attribution des noms de domaine.

**Correction.** Je force la réplication **entrante** (même commande, sans le `P`) :

```powershell
repadmin /syncall /Ade
```

![Réplication entrante](images/44-syncall-entrant.png)

La commande d'activation répond alors `La valeur spécifiée existe déjà` (erreur 8323) : la corbeille était **déjà activée depuis le 29/11**. Je le confirme sur les deux DC et dans le Centre d'administration AD (`dsac.exe`) :

```powershell
Get-ADOptionalFeature -Filter 'Name -like "Recycle*"' | Select-Object Name, EnabledScopes | Format-List
Get-ADOptionalFeature -Filter 'Name -like "Recycle*"' -Server WIN-2JIO9MBLD23 | Select-Object Name, EnabledScopes | Format-List
```

![La corbeille est déjà activée](images/45-corbeille-valeur-existe.png)

![EnabledScopes sur les deux DC](images/46-corbeille-enabledscopes.png)

![Conteneur Deleted Objects](images/47-dsac-deleted-objects.png)

`EnabledScopes` contient `CN=Partitions` et les `NTDS Settings` des deux DC. Dans `dsac`, le conteneur **Deleted Objects** est présent et **Activer la Corbeille...** est grisé.

**Leçon :** après un démarrage du labo, je vérifie `repadmin /showrepl` avant toute opération d'administration sur l'annuaire. Ce point compte aussi pour le scénario **S4** (panne de AD-DC).

### 7.3 Sauvegarde de AD-DC

**La stratégie est bien en place** (`Get-WBPolicy`) : état du système, chaque jour à 21:00, vers `\\10.2.121.14\sauvegarde-ad`.

![Stratégie et résumé des sauvegardes](images/48-wbpolicy-vsscopybackup.png)

Le journal **Microsoft-Windows-Backup** donne l'historique (ID 1 : démarrage, ID 4 : réussite, ID 14 : fin) :

```powershell
Get-WinEvent -LogName 'Microsoft-Windows-Backup' -MaxEvents 10 | Format-List TimeCreated, Id, Message
```

![Journal Backup](images/49-journal-backup.png)

| Sauvegarde | Début | Fin | Résultat |
| --- | --- | --- | --- |
| 28/11 | 21:00 | 23:06 | ✅ ID 4 |
| 29/11 | 21:00 | 23:05 | ✅ ID 4 |
| 30/11 | 21:00 | aucune | ❌ interrompue par l'arrêt du labo |
| 03/12 | **09:13** | **11:38** | ✅ **rattrapée** au démarrage de AD-DC |

Contrairement à TrueNAS, la Sauvegarde Windows Server **rattrape** la sauvegarde planifiée manquée dès le démarrage du serveur. Celle du 03/12 a duré 2 h 25 au lieu de 2 h 05 : elle tournait pendant que toutes les VM du labo démarraient sur le même stockage.

![Fin de la sauvegarde du 03/12](images/57-wbjob-03-12.png)

![Résumé après la sauvegarde du 03/12](images/56-wbsummary-03-12.png)

**Aucune sauvegarde restaurable pendant 2 h 25.** Pendant la sauvegarde de rattrapage, `wbadmin get versions` répondait « Aucune sauvegarde n'a été trouvée » (capture du journal ci-dessus) : Windows remplace l'ancienne sauvegarde par la nouvelle. Et la tâche de snapshots de `Sauvegardes/AD` (1 h) n'avait **jamais tourné**, car le labo était éteint à 1 h les 01, 02 et 03/12 : `USED` égal à `REFER` montre qu'aucun snapshot ne gardait l'ancienne copie.

![Sauvegardes/AD sans snapshot](images/50-taille-sauvegardes-ad.png)

Si la sauvegarde avait échoué en cours de route, il n'y aurait plus eu aucune sauvegarde de l'AD. C'est exactement le risque que couvre le snapshot de 1 h (§ 5.6).

**Snapshot manuel.** Pour protéger tout de suite la nouvelle sauvegarde, j'ai pris un snapshot manuel de `Sauvegardes/AD`. Le premier, pris à 11:22, était **trop tôt** : `Get-WBJob -Previous 1` montrait encore la sauvegarde du 29/11, celle du 03/12 n'était pas finie. Je l'ai supprimé et j'en ai repris un à 11:45, après la fin (11:38).

![Sauvegarde encore en cours à 11:22](images/51-wbjob-sauvegarde-en-cours.png)

![Snapshot pris après la sauvegarde](images/58-snapshot-manuel-ad-complet.png)

![Tâche de snapshots de 1 h](images/59-tache-snapshots-ad-pending.png)

Un snapshot `manual-...` n'est **jamais supprimé automatiquement**. Je le supprime à la main une fois que la tâche de 1 h a créé son premier snapshot `auto-...`.

**Sauvegarde copie ou complète.** `Get-WBPolicy` affiche `VssBackupOptions : VssCopyBackup`, alors que la stratégie devait être en `VssFullBackup`. La modification de la stratégie existante échoue :

```powershell
$policy = Get-WBPolicy -Editable
Set-WBVssBackupOptions -Policy $policy -VssFullBackup
Set-WBPolicy -Policy $policy
```

```
Set-WBPolicy : Les informations d'identification entrées sont incorrectes ou ne possèdent pas
d'autorisations en écriture sur le dossier partagé distant.
```

**Cause :** une stratégie relue avec `-Editable` ne contient pas le mot de passe de `svc-sauvegarde`, et Windows refuse de l'enregistrer sans lui. C'est sans doute pour cette raison que la stratégie était restée en mode copie le 29/11.

Mais `repadmin /showbackup` montre que l'AD a bien **enregistré** la sauvegarde du 29/11 (attribut `dSASignature` à 23:05:15 sur les 5 partitions), alors qu'elle a été faite avec cette stratégie en mode copie :

![Modification refusée et repadmin /showbackup](images/53-vssfull-refuse-showbackup.png)

**Décision :** je garde `VssCopyBackup`, qui fonctionne. J'ai corrigé le § 5.4 en conséquence. Pour passer un jour en sauvegarde complète, il faudra recréer toute la stratégie avec `New-WBPolicy`, et pas modifier l'existante.

### 7.4 Sauvegarde des configurations Linux

Avec `Persistent=true`, le timer rattrape au démarrage de la VM la sauvegarde de 2 h manquée. Le résultat dépend de l'heure de démarrage :

| VM | Démarrage | Résultat |
| --- | --- | --- |
| Client-Linux-Debian | 11:24, après TrueNAS | ✅ archive `config_2026-12-03_11-24.tar.gz` |
| SUPERVISION | 09:07, avant que TrueNAS soit prêt | ❌ `Dependency failed`, aucune archive |

![Échec du rattrapage sur SUPERVISION](images/54-supervision-echec-dependance.png)

![Rattrapage réussi sur Client-Linux-Debian](images/55-debian-rattrapage-ok.png)

Le journal du montage donne la cause exacte :

```bash
journalctl -b -u 'mnt-sauvegarde\x2dlinux.mount' --no-pager | tail -15
```

```
mount error(113): could not connect to 10.2.121.14Unable to find suitable address.
```

![Erreur 113 au montage](images/60-supervision-montage-erreur-113.png)

![Montage réussi sur Debian](images/61-debian-montage-ok.png)

L'erreur **113** signifie « hôte injoignable » : TrueNAS n'avait pas fini de démarrer. Avec `RequiresMountsFor`, l'échec du montage a fait échouer le service **par dépendance**. systemd ne relance pas un service bloqué par une dépendance, même avec `Restart=` : SUPERVISION n'aurait pas eu de sauvegarde avant le lendemain 2 h.

**Correction** (fichiers à jour dans [`scripts/`](scripts/) et [`systemd/`](systemd/)) :

1. **Le script vérifie lui-même le montage.** `ls` déclenche le montage automatique, puis `findmnt -t cifs` vérifie que c'est bien le partage de TrueNAS. Sinon, le script s'arrête en erreur. Ce contrôle empêche aussi d'écrire l'archive sur le disque local de la VM, comme sur Debian le 30/11 (§ 6.7) :

   ```bash
   ls "$PARTAGE" > /dev/null
   if ! findmnt -t cifs "$PARTAGE" > /dev/null; then
       echo "Partage $PARTAGE non monté : TrueNAS injoignable ?" >&2
       exit 1
   fi
   ```

2. **Le service réessaie.** `RequiresMountsFor` est retiré. L'échec devient un échec du script lui-même, que systemd relance toutes les 15 minutes jusqu'à la réussite :

   ```ini
   [Service]
   Type=oneshot
   ExecStart=/usr/local/bin/sauvegarde_config.sh
   Restart=on-failure
   RestartSec=15min
   ```

J'ai appliqué la correction sur les deux VM, puis relancé le service : nouvelles archives à 11:52 (SUPERVISION) et à 12:19 (Debian), et métrique à jour (`1.796295126e+09` = 03/12/2026 11:52:06).

![Nouveau service sur SUPERVISION](images/62-supervision-nouveau-service.png)

![Nouveau service sur Debian](images/63-debian-nouveau-service.png)

Sur Debian, j'avais modifié le service mais pas le script : `grep findmnt` ne trouvait rien. J'ai remplacé le script en entier par la version du dépôt, après en avoir gardé une copie dans `/root/sauvegarde_config.sh.ancien`.

![Contrôle absent du script sur Debian](images/67-debian-bloc-absent.png)

![Script corrigé sur Debian](images/68-debian-script-corrige.png)

**Test de la reprise automatique sur SUPERVISION.** Je reproduis la panne du démarrage sans toucher à TrueNAS : une route `unreachable` rend TrueNAS injoignable pour cette VM seulement, avec la même erreur « hôte injoignable » :

```bash
umount /mnt/sauvegarde-linux
ip route add unreachable 10.2.121.14/32
systemctl start sauvegarde-config.service          # échoue
systemctl status sauvegarde-config.service --no-pager
ip route del unreachable 10.2.121.14/32            # TrueNAS de nouveau joignable
```

![Panne de TrueNAS simulée](images/64-supervision-test-panne-truenas.png)

| Heure | Événement |
| --- | --- |
| 11:56:05 | `ls: impossible d'ouvrir le répertoire '/mnt/sauvegarde-linux': Aucun périphérique de ce type`, `status=2`, service en `activating (auto-restart)` |
| 12:11:05 | `Scheduled restart job, restart counter is at 1` : nouvel essai automatique, 15 min plus tard |
| 12:11:06 | `Finished`, archive `config_2026-12-03_12-11.tar.gz`, service `inactive (dead)` avec `status=0/SUCCESS` |

![Reprise automatique : journal](images/65-supervision-reprise-auto-journal.png)

![Reprise automatique : état du service](images/66-supervision-reprise-auto-status.png)

### 7.5 Bilan : démarrage du labo

| Composant | Tâche manquée pendant l'arrêt | Au redémarrage |
| --- | --- | --- |
| TrueNAS (snapshots, réplication) | Non rattrapée | Un point de restauration perdu par jour d'arrêt |
| Sauvegarde Windows Server | Rattrapée au démarrage de AD-DC | ✅ |
| Timers systemd (`Persistent=true`) | Rattrapés au démarrage de la VM | ✅ Si TrueNAS n'est pas prêt, nouvel essai toutes les 15 min |
| Annuaire | Réplication entrante en échec si DC-SECONDAIRE est absent | Opérations FSMO refusées jusqu'à `repadmin /syncall /Ade` |

Pour éviter ces problèmes, je démarre le labo dans cet ordre :

1. DC-SECONDAIRE ;
2. AD-DC ;
3. TrueNAS, puis j'attends que son interface web réponde ;
4. SUPERVISION et Client-Linux-Debian ;
5. sur AD-DC, je vérifie `repadmin /showrepl`.

En entreprise, les serveurs tournent en continu et la question ne se pose qu'après une coupure. L'alerte « Sauvegarde en retard » de l'étape 6 (§ 8) signale désormais une sauvegarde manquée.

### 7.6 Résultats

| Test | Résultat attendu | Résultat obtenu |
| --- | --- | --- |
| Snapshot quotidien de 20 h sur `Stockage/Services` | Un snapshot chaque soir | ✅ 27 au 30/11 ; 01 et 02/12 manquants (TrueNAS éteint) |
| Réplication automatique de 20 h | Mêmes snapshots sur `Sauvegardes/Services` | ✅ 5 snapshots sur les 9 datasets, identiques à la source |
| Snapshot horaire | Un snapshot par heure si des fichiers ont changé | ⏳ aucune modification pendant les plages de la tâche ; à tester |
| Corbeille AD sur les deux DC | `EnabledScopes` non vide | ✅ |
| Sauvegarde de l'état du système | Une réussite chaque soir | ✅ 28/11, 29/11 et 03/12 (rattrapage) ; 30/11 interrompue par l'arrêt du labo |
| Sauvegarde enregistrée par l'AD | Date récente dans `repadmin /showbackup` | ✅ 29/11/2026 23:05:15, en mode copie |
| Snapshot de 1 h de `Sauvegardes/AD` | Un snapshot `auto-...` chaque nuit | ⏳ jamais lancé (labo éteint) ; snapshot manuel pris le 03/12 à 11:45 ; à vérifier le 04/12 |
| Rattrapage de la sauvegarde Linux au démarrage | Nouvelle archive | ✅ Debian ; ❌ SUPERVISION avant correction |
| Reprise automatique si TrueNAS est injoignable | Nouvel essai et réussite 15 min plus tard | ✅ SUPERVISION, 11:56 → 12:11 |

---

## 8. Étape 6 : supervision des sauvegardes

Une sauvegarde qui échoue sans que personne ne le voie ne protège rien. Les vérifications du 03/12 l'ont montré : sans le relevé manuel, l'échec de SUPERVISION au démarrage serait passé inaperçu. Cette étape relie les sauvegardes à la supervision de l'[AP 1](../../../AP%201/Supervision/Supervision.md) (Prometheus et Grafana sur SUPERVISION).

### 8.1 Une seule métrique pour les trois machines

Chaque machine publie la date de sa dernière sauvegarde réussie sous le **même nom** : `sauvegarde_derniere_reussite_timestamp_seconds`. Une seule règle d'alerte couvre ainsi les trois machines, et Prometheus ajoute le label `machine` (`supervision`, `clamav`, `ad-dc`) défini dans l'AP 1.

| Machine | Source | Fichier lu par l'exporter |
| --- | --- | --- |
| SUPERVISION, Client-Linux-Debian | `sauvegarde_config.sh` (étape 5), à la fin de chaque sauvegarde réussie | `/var/lib/prometheus/node-exporter/sauvegarde.prom` (node_exporter, port 9100) |
| AD-DC | [`sauvegarde_ad_metrics.ps1`](scripts/sauvegarde_ad_metrics.ps1), qui lit `Get-WBSummary` toutes les 15 min | `C:\Program Files\windows_exporter\textfile_inputs\sauvegarde.prom` (windows_exporter, port 9182) |

Le script d'AD-DC publie aussi le code de résultat de la dernière sauvegarde (`sauvegarde_dernier_resultat`, 0 = réussie) et `sauvegarde_en_cours`. Il suit les mêmes règles que `ad_users_metrics.ps1` de l'AP 1 : fins de ligne LF, UTF-8 sans BOM, écriture dans un `.tmp` puis renommage, script enregistré en UTF-8 avec BOM dans `C:\Scripts`, dossier réservé aux Administrateurs et à SYSTEM.

**Installation sur AD-DC :**

```powershell
Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/Ghouly-alt/INFRA-SISR-Loic/main/AP%202/Docs/Sauvegarde/scripts/sauvegarde_ad_metrics.ps1' -OutFile C:\Scripts\sauvegarde_ad_metrics.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File C:\Scripts\sauvegarde_ad_metrics.ps1
Get-Content 'C:\Program Files\windows_exporter\textfile_inputs\sauvegarde.prom'

$action   = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\sauvegarde_ad_metrics.ps1"'
$trigger  = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15)
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName "Prometheus - sauvegarde AD" -Action $action -Trigger $trigger -Settings $settings -User "NT AUTHORITY\SYSTEM" -RunLevel Highest
```

![Script AD-DC et tâche planifiée](images/69-ad-script-tache-sauvegarde.png)

`1796285586` correspond au 03/12/2026 à 09:13:06, l'heure de début de la sauvegarde de rattrapage. Les accents illisibles (`DÃ©but`) ne viennent que de l'affichage : Windows PowerShell 5.1 lit un fichier UTF-8 sans BOM comme s'il était dans l'ancien encodage de Windows. Le fichier est correct, comme le montre `curl` depuis SUPERVISION.

### 8.2 Les alertes

Comme les 10 alertes de l'AP 1, les règles sont des **alertes Grafana**, décrites dans un fichier de *provisioning* : [`config/alertes-sauvegardes.yaml`](config/alertes-sauvegardes.yaml), dossier Grafana **Sauvegardes**. Le cahier des charges prévoyait une règle dans Prometheus. J'ai préféré garder toutes les alertes au même endroit.

| Règle | Requête | Se déclenche si… | Délai | Gravité |
| --- | --- | --- | --- | --- |
| Sauvegarde en retard | `time() - sauvegarde_derniere_reussite_timestamp_seconds` | Pas de sauvegarde réussie depuis plus de **28 h** | 10 min | warning |
| Échec de la sauvegarde de AD-DC | `abs(sauvegarde_dernier_resultat)` | Le code de la dernière sauvegarde n'est pas 0 | immédiat | warning |
| Information de sauvegarde absente | `up{job=~"node\|windows"} == 1 unless on(instance) sauvegarde_derniere_reussite_timestamp_seconds` | La machine répond à Prometheus mais ne publie pas la métrique (script jamais lancé, fichier supprimé) | 20 min | warning |

**Pourquoi 28 h et pas 26 h comme prévu.** Pour AD-DC, Windows retient l'heure de **début** de la sauvegarde (21 h), qui dure environ 2 h. Le lendemain, juste avant que la nouvelle sauvegarde réussisse, l'âge affiché atteint déjà 26 h 30. Un seuil à 26 h déclencherait une fausse alerte chaque soir. Avec 28 h, une sauvegarde quotidienne manquée est signalée au plus tard le lendemain matin.

**Pourquoi la troisième règle.** Si le fichier `.prom` disparaît, la métrique disparaît aussi : la règle de retard ne voit plus rien et resterait en **Normal**. La troisième règle compare la liste des machines qui répondent (`up == 1`) à celles qui publient la métrique.

> Si DC-SECONDAIRE est un jour ajouté au job `windows`, cette règle se déclenchera pour lui, puisqu'il n'est pas sauvegardé. Il faudra alors l'exclure de la requête.

**Installation sur SUPERVISION** (même méthode que pour les alertes AD de l'AP 1) :

```bash
curl -s http://10.2.121.2:9182/metrics | grep ^sauvegarde
curl -s 'http://localhost:9090/api/v1/query?query=sauvegarde_derniere_reussite_timestamp_seconds' | grep -o '"machine":"[^"]*"'

cd /etc/grafana/provisioning/alerting
curl -fsSL -o alertes-sauvegardes.yaml 'https://raw.githubusercontent.com/Ghouly-alt/INFRA-SISR-Loic/main/AP%202/Docs/Sauvegarde/config/alertes-sauvegardes.yaml'
UID_PROM=$(curl -s -u admin http://localhost:3000/api/datasources/name/prometheus | grep -o '"uid":"[^"]*"' | cut -d'"' -f4); echo "$UID_PROM"
sed -i "s/PROM_UID/$UID_PROM/g" alertes-sauvegardes.yaml && grep -c "$UID_PROM" alertes-sauvegardes.yaml
chown root:grafana alertes-sauvegardes.yaml && chmod 640 alertes-sauvegardes.yaml && systemctl restart grafana-server
```

`grep -c` affiche **4** : les 3 règles, plus le commentaire d'en-tête du fichier qui contient aussi le mot remplacé.

![Les 3 machines dans Prometheus, installation des alertes](images/70-supervision-metriques-alertes.png)

![Les 3 règles en Normal](images/71-alertes-sauvegardes-normal.png)

### 8.3 Le tableau de bord

[`config/dashboard-sauvegardes.json`](config/dashboard-sauvegardes.json) s'importe comme ceux de l'AP 1 (**Dashboards → New → Import**, source **prometheus**). Il affiche :
- l'**âge** de la dernière sauvegarde réussie de chaque machine : vert, orange au-delà de 26 h, rouge au-delà de 28 h ;
- la **date** de la dernière sauvegarde réussie ;
- pour AD-DC, le **résultat** de la dernière sauvegarde et si une sauvegarde est **en cours**. Pendant une sauvegarde, la seule copie restaurable est celle du snapshot de `Sauvegardes/AD` (§ 7.3) ;
- une **courbe sur 7 jours** : l'âge monte d'une heure par heure et retombe à chaque sauvegarde, avec le seuil de 28 h en rouge.

![Tableau de bord Sauvegardes](images/72-dashboard-sauvegardes.png)

### 8.4 Tests des alertes

Pour ne pas attendre 28 h, je fausse la date de la dernière sauvegarde sur Client-Linux-Debian (`machine="clamav"`). Le fichier est réécrit par la prochaine sauvegarde réussie.

**Test 1 : sauvegarde en retard.** Je fais croire que la dernière sauvegarde date de 30 h :

```bash
echo "sauvegarde_derniere_reussite_timestamp_seconds $(( $(date +%s) - 30*3600 ))" > /var/lib/prometheus/node-exporter/sauvegarde.prom
```

La case `clamav` passe au rouge (« 1 day ») et la règle passe en **Pending** : Grafana a vu le problème et attend le délai de 10 minutes.

![Test du retard : Pending](images/73-test-retard-pending.png) ![Test du retard : case rouge](images/74-test-retard-dashboard-rouge.png)

Je relance ensuite une vraie sauvegarde (`systemctl start sauvegarde-config.service`) : la case revient au vert (27 secondes) et la règle en **Normal**.

![Après la sauvegarde : case verte](images/75-test-retard-dashboard-retour.png) ![Après la sauvegarde : Normal](images/76-test-retard-normal.png)

Lors de ce premier essai, j'ai relancé la sauvegarde avant la fin du délai : l'alerte n'a pas eu le temps de passer en **Firing**. J'ai refait le test le 03/12 à 18:48 en attendant plus de 10 minutes. La règle passe alors en **Firing** (icône rouge), puis revient en **Normal** après la relance de la sauvegarde :

![Faux âge de 30 h, à 18:48](images/81-test-firing-commande.png)

![Firing](images/82-test-firing.png) ![Retour en Normal](images/83-test-firing-retour-normal.png)

**Test 2 : information absente.** Je retire le fichier de la métrique :

```bash
mv /var/lib/prometheus/node-exporter/sauvegarde.prom /root/sauvegarde.prom.test
```

La case `clamav` disparaît du tableau de bord, et « Information de sauvegarde absente » passe en **Pending** pour cette machine. La sauvegarde relancée recrée le fichier : la case revient et la règle repasse en **Normal**.

![Test de l'information absente : case disparue](images/77-test-absente-dashboard.png) ![Test de l'information absente : Pending](images/78-test-absente-pending.png)

![Après la sauvegarde : case revenue](images/79-test-absente-dashboard-retour.png) ![Après la sauvegarde : Normal](images/80-test-absente-normal.png)

| Test | Résultat attendu | Résultat obtenu |
| --- | --- | --- |
| Métrique publiée par les 3 machines | `supervision`, `clamav`, `ad-dc` dans Prometheus | ✅ |
| Alertes installées | 3 règles **Normal** dans le dossier Sauvegardes | ✅ |
| Tableau de bord | Âge, date et état de chaque sauvegarde | ✅ |
| Faux âge de 30 h | Case rouge, **Pending** puis **Firing** après 10 min | ✅ |
| Retour d'une vraie sauvegarde | Case verte, règle **Normal** | ✅ |
| Fichier `.prom` retiré | Case disparue, « Information absente » en **Pending** | ✅ (sauvegarde relancée avant les 20 min du délai) |
| Échec de la sauvegarde de AD-DC | Règle en **Firing** si le code est différent de 0 | ⏳ non testé : il faudrait suspendre la tâche planifiée et modifier le fichier à la main |
