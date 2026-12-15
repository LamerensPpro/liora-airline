# Liora Airlines — Prédiction du retard des vols à Paris

Pipeline data de bout en bout, déployé sur Google Cloud : collecte des vols et de la météo, entrepôt de données en couches, modèle de machine learning et application de prédiction.

**Question métier** : un vol qui arrive à Roissy-CDG, Orly ou Beauvais aura-t-il plus de 15 minutes de retard ? La prédiction n'utilise que des données gratuites, connues avant le vol.

> Projet de fin de formation Data Engineer (Liora / DataScientest, promotion septembre 2026), réalisé en binôme avec Hervé Cyr. Note : 16/20.
> Après la soutenance, le projet a été migré et repris seul sur mon propre compte GCP (décembre 2026).

---

## En bref

| | |
|---|---|
| Données | 146 000 vols atterris à Paris, 4,3 millions d'heures de météo, environ 320 aéroports de départ |
| Sources | [AirLabs](https://airlabs.co) (horaires de vols) · [Open-Meteo](https://open-meteo.com) (archive et prévisions météo) |
| Entrepôt | PostgreSQL en couches raw → silver → gold (modèle en étoile) → marts, transformé par dbt |
| Orchestration | Airflow (ingestion, dbt, entraînement hebdomadaire) · Cloud Scheduler (collecte) |
| Modèle | XGBoost et Random Forest (scikit-learn), registre des modèles en base, mise en ligne sans redémarrage |
| Exposition | API FastAPI (clé d'API) · interface Streamlit |
| Infrastructure | GCP : VM Compute Engine (Docker Compose), Cloud Run, Cloud Storage, Artifact Registry, Secret Manager |
| CI/CD | GitHub Actions : lint, 60 tests, build des images modifiées, déploiement, tests de fumée |
| Coût | ≈ 8 € par mois (VM allumée environ 1h45 par jour) |

---

## Architecture

```mermaid
flowchart LR
    subgraph EXT[Sources]
        AL[AirLabs API]
        OMA[Open-Meteo Archive]
        OMF[Open-Meteo Forecast]
    end

    subgraph GCP[Google Cloud]
        SCH[Cloud Scheduler] --> CR[Cloud Run<br/>collecte AirLabs]
        CR -->|CSV| GCS[(Cloud Storage)]
        SM[(Secret Manager)]
        AR[(Artifact Registry)]

        subgraph VM[VM — Docker Compose, allumée 1h45/jour]
            AF[Airflow]
            SP[Spark]
            DBT[dbt]
            PG[(PostgreSQL)]
            API[FastAPI]
            ST[Streamlit]
        end
    end

    AL --> CR
    GCS --> SP
    OMA --> SP
    SP --> PG
    DBT --> PG
    AF --> SP & DBT
    PG --> API
    OMF --> API
    API --> ST
    AR -.images.-> VM
    SM -.secrets.-> CR & SP
```

**Choix principal** : séparer la collecte du traitement.

- La collecte tourne sur Cloud Run, en serverless, toutes les 2 heures, nuit comprise. AirLabs ne renvoie en effet les vols atterris que sur les 2 dernières heures. Les fichiers bruts sont déposés dans un bucket, qui sert de zone d'atterrissage.
- Tout le reste tourne sur une seule VM, allumée une fois par jour pendant environ 1h45. Le chargement est idempotent et rattrape les fichiers accumulés.
- Résultat : un coût d'environ 8 € par mois, contre environ 50 € avec une VM allumée en permanence.

---

## Pipeline de données

1. **Collecte** (Cloud Run) : vols atterris à CDG, ORY et BVA, avec pagination et choix automatique d'une clé d'API valide. Un CSV est écrit dans le bucket.
2. **Ingestion** (Spark, Airflow) : chargement idempotent dans `raw.airlabs_schedules` (`ON CONFLICT DO NOTHING`), puis archivage des fichiers traités.
3. **Météo** (Spark, Airflow) : calcul des jours manquants par aéroport, de départ comme d'arrivée, puis un appel Open-Meteo par aéroport. Arrêt propre en cas de quota dépassé, avec reprise à l'exécution suivante.
4. **Transformations** (dbt, 15 modèles et leurs tests) :
   - **silver** : nettoyage, passage en UTC, dédoublonnage des vols en partage de code, résolution des codes aéroports ;
   - **gold** : modèle en étoile (`fact_flights`, `fact_weather_hourly`, dimensions) ;
   - **marts** : table d'entraînement et agrégats de retards par heure, compagnie et aéroport.
5. **Entraînement** (hebdomadaire) : Random Forest et XGBoost. Le découpage train/test se fait par jours entiers, pour éviter la fuite d'information météo. Les scores sont enregistrés dans `ml.model_runs`.
6. **Prédiction** (API) : la prévision météo au départ et à l'arrivée est récupérée, puis les variables sont reconstruites à l'identique de l'entraînement, avant l'appel au modèle actif.

**Variables du modèle** : compagnie, aéroports, jour de la semaine, heure d'arrivée locale, ainsi que 15 variables météo à l'arrivée et 15 au départ.

---

## Résultats

| Modèle | AUC | Rappel (retards détectés) |
|---|---|---|
| XGBoost (en ligne) | 0,62 | 0,35 |
| Random Forest | 0,65 | ≈ 0 au seuil de 0,5 |

L'AUC se situe entre 0,6 et 0,7 selon les entraînements. La première cause de retard, le retard de l'avion sur son vol précédent, n'est pas disponible gratuitement avant le vol, ce qui limite la performance atteignable. Le choix du modèle mis en ligne reste une décision humaine, prise dans l'interface.

---

## Sécurité et exploitation

- **Aucune clé de compte de service.** GitHub Actions s'authentifie auprès de GCP par Workload Identity Federation (jeton OIDC temporaire, limité à ce dépôt). La VM et Cloud Run utilisent leur propre identité de service.
- **Aucun port ouvert sur Internet.** L'accès SSH et la redirection des interfaces passent uniquement par un tunnel IAP (Identity-Aware Proxy). La VM n'a pas d'IP fixe.
- **Moindre privilège.** Un compte de service dédié est attribué à la VM et un autre au déploiement, plutôt que le compte par défaut, qui a le rôle Éditeur sur tout le projet.
- **Gestion des secrets.** Secret Manager sert de référence, et GitHub Secrets n'en reçoit qu'une copie. L'historique Git a été purgé des anciens mots de passe (`git filter-repo`).
- **Coûts maîtrisés.** Un horaire d'instance démarre et arrête la VM, et un budget avec alertes surveille la dépense.

---

## Mon rôle

- **Projet initial, en binôme** : passage du pipeline en UTC, couches gold et marts, entraînement et registre des modèles, prédiction dans l'API.
- **Migration, réalisée seul** : infrastructure GCP complète, déploiement par Workload Identity et tunnel IAP, sécurisation et maîtrise des coûts.

---

## Organisation du dépôt

```
.github/workflows/    CI/CD : stack de la VM, collecteur Cloud Run
docker/               un Dockerfile par service, scripts d'initialisation PostgreSQL
docker-compose.yaml   stack déployée sur la VM
src/airlabs_collect/  collecteur Cloud Run (+ tests)
src/spark/            ingestion, météo, entraînement (+ tests)
src/dbt/              modèles raw / silver / gold / marts
src/airflow/dags/     DAG d'orchestration
src/api/              API FastAPI (+ tests)
src/frontend/         interface Streamlit
docs/                 documentation technique détaillée
infra/                Terraform du projet de formation (référence)
```

La documentation complète se trouve dans [docs/DOCUMENTATION_TECHNIQUE.md](docs/DOCUMENTATION_TECHNIQUE.md) : architecture, modèle de données, CI/CD, sécurité, exploitation et dette technique.

---

## Lancer le projet

**Prérequis** : un projet GCP, un bucket, un registre Docker, des secrets dans Secret Manager et GitHub Secrets (la liste figure au §13 de la documentation), puis une VM avec Docker.

```bash
# Tests
cd src && pytest spark/tests api/tests airlabs_collect/tests

# Déploiement : automatique à chaque push sur master, ou manuel
gh workflow run build-push-docker.yml --ref master

# Accès aux interfaces par le tunnel IAP (Airflow 8080, Streamlit 8501, API 8000)
gcloud compute ssh <vm> --zone=<zone> --tunnel-through-iap \
  --ssh-flag="-L 8080:localhost:8080" --ssh-flag="-L 8501:localhost:8501" \
  --ssh-flag="-L 8000:localhost:8000" --ssh-flag="-N"
```

---

## Limites et pistes

- La performance du modèle est limitée par les données disponibles (pas de rotation des avions), et l'historique ne couvre que quelques mois, sans effet de saison.
- Pas encore de supervision (Prometheus / Grafana) ni de relance automatique (retries) dans Airflow.
- L'enchaînement des DAG repose sur un décalage horaire, et non sur des dépendances explicites.
- Pistes : Terraform appliqué au projet actuel, vérification automatique des secrets dans la CI, Kubernetes en local.

---

## Crédits

Projet initial réalisé avec **Hervé Cyr** dans le cadre de la formation Data Engineer Liora / DataScientest.

**Pascal Lamerens** — Data Engineer · [GitHub](https://github.com/LamerensPpro)
