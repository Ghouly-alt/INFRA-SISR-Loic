# Sauvegarde et PRA - AP 2 GSBLOLO

Je présente ici la mise en place de la sauvegarde de mon infrastructure, avec mes propres captures d'écran. Le cahier des charges complet (objectifs RPO / RTO, architecture, scénarios de PRA) est dans le [README de l'AP 2](../../README.md).

> **Prérequis :** TrueNAS (VM 803, 10.2.121.14) est installé, relié à l'annuaire et partage déjà les dossiers des services (voir la documentation [TrueNAS](../../../Structure%20du%20r%C3%A9seau/Docs/TrueNAS/TrueNAS.md)).
>
> **Date de réalisation :** 27/11/2026 (étapes 1 à 3), 29/11/2026 (étape 4), 30/11/2026 (étape 5)
> **État :** étapes 1 à 5 terminées et testées.

---

## Sommaire

1. [Étape 1 : pool Sauvegardes, compte de service et partages](#1-étape-1--pool-sauvegardes-compte-de-service-et-partages)
2. [Dépannage : erreurs rencontrées](#2-dépannage--erreurs-rencontrées)
3. [Étape 2 : snapshots des partages et Versions précédentes](#3-étape-2--snapshots-des-partages-et-versions-précédentes)
4. [Étape 3 : réplication vers le pool Sauvegardes](#4-étape-3--réplication-vers-le-pool-sauvegardes)
5. [Étape 4 : corbeille AD et sauvegarde de l'état du système](#5-étape-4--corbeille-ad-et-sauvegarde-de-létat-du-système)
6. [Étape 5 : sauvegarde des configurations Linux](#6-étape-5--sauvegarde-des-configurations-linux)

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
Set-WBVssBackupOptions -Policy $policy -VssFullBackup
Set-WBSchedule -Policy $policy -Schedule 21:00
Set-WBPolicy -Policy $policy
```

`Get-WBPolicy` affiche ensuite `SystemState : True`, la cible `\\10.2.121.14\sauvegarde-ad` et l'horaire 21:00.

**Pourquoi `-VssFullBackup` :** ma première stratégie, créée sans cette ligne, utilisait l'option par défaut `VssCopyBackup`. Une sauvegarde « copie » n'est pas enregistrée comme sauvegarde par l'Active Directory, et le DC finit par signaler dans ses journaux (événement **2089**) qu'il n'a jamais été sauvegardé. Pour un contrôleur de domaine, il faut une sauvegarde **complète**. Je vérifie le réglage avec :

```powershell
Get-WBVssBackupOptions -Policy (Get-WBPolicy)
```

Résultat attendu : `VssFullBackup`.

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
| Sauvegarde complète (VSS) | `VssFullBackup` | ⏳ à vérifier |
| Snapshot de `Sauvegardes/AD` | Un snapshot `auto-..._01-00` chaque nuit | ⏳ à vérifier le 01/12/2026 |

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
1. crée l'archive `config_AAAA-MM-JJ_HH-MM.tar.gz` dans un dossier au nom de la machine (`hostname -s`) ;
2. vérifie qu'elle est lisible (`tar -tzf`) ;
3. supprime les archives de plus de 14 jours ;
4. écrit la date de la réussite dans `/var/lib/prometheus/node-exporter/sauvegarde.prom`, lu par le collecteur textfile de node_exporter (même mécanisme que `clamav_metrics.sh` dans l'AP 1).

Avec `set -euo pipefail`, le script s'arrête à la première erreur : la date de réussite n'est alors pas mise à jour, et l'alerte de l'étape 6 se déclenchera.

**Un code de `tar` toléré :** `tar` renvoie le code **1** quand un fichier change pendant sa lecture. C'est possible pour `grafana.db` si Grafana écrit dedans au même moment. Sans tolérance, le script échouerait pour rien. Le code **2** (fichier absent, partage inaccessible) fait toujours échouer le script :

```bash
tar -czf "$ARCHIVE" --files-from="$LISTE" || [ $? -eq 1 ]
```

### 6.5 Lancement automatique

Le service [`sauvegarde-config.service`](systemd/sauvegarde-config.service) lance le script, et le timer [`sauvegarde-config.timer`](systemd/sauvegarde-config.timer) le déclenche chaque nuit à **2 h**. `Persistent=true` rattrape le lancement si la VM était éteinte à 2 h.

`RequiresMountsFor=/mnt/sauvegarde-linux` fait monter le partage avant le lancement du script.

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
| Lancement automatique de 2 h | Nouvelle archive chaque nuit | ⏳ à vérifier le 01/12/2026 | ⏳ à vérifier le 01/12/2026 |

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
- `RequiresMountsFor` ne protège que si le montage est déclaré dans `/etc/fstab` : il faut toujours tester le montage (§ 6.2) avant le script.
