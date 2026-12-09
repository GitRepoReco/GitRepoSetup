-- ========================================================
-- 06_schema_topics.sql
-- Schéma du service de topics (GitRepoTopics) : versions de modèles, tâches d'entraînement / d'assignation / d'évaluation,
-- topics et centroïdes, distribution de chaque repo sur les topics, évaluations hors-ligne et journal des prédictions.
--
-- Tout est PAR VERSION de modèle (model_id) : supprimer une version supprime en cascade ses topics, ses assignations et ses évaluations.
-- Le service lit github.*, embedding.* et profiles.* (lecture seule) et n'écrit que dans le schéma `topics`.
-- ========================================================

CREATE SCHEMA IF NOT EXISTS topics;

-- --------------------------------------------------------
-- Versions de modèles (le registre).
--   training  : entraînement en cours      candidate : entraîné, pas encore en service
--   active    : modèle servi (UN SEUL)     archived  : ancien modèle conservé          failed : entraînement échoué
-- Les centroïdes sont dans topics.topics (un par topic) ; params et metrics sont libres (JSON) pour rester extensibles.
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS topics.model_versions (
    id                BIGSERIAL PRIMARY KEY,
    name              VARCHAR(80)  NOT NULL,
    algorithm         VARCHAR(20)  NOT NULL CHECK (algorithm IN ('bertopic', 'knn_embedding')),
    status            VARCHAR(10)  NOT NULL DEFAULT 'training' CHECK (status IN ('training', 'candidate', 'active', 'archived', 'failed')),
    params            JSONB        NOT NULL DEFAULT '{}'::jsonb,   -- hyperparamètres utilisés (copie exacte : rejouable)
    metrics           JSONB        NOT NULL DEFAULT '{}'::jsonb,   -- métriques d'entraînement (taux d'outliers, diversité, cohérence...)
    n_topics          INTEGER,
    n_fit_repos       INTEGER,
    embedding_model   VARCHAR(100),
    data_fingerprint  JSONB        NOT NULL DEFAULT '{}'::jsonb,   -- empreinte des données d'entraînement (nombre d'embeddings, dernière date...)
    notes             TEXT,
    created_by        VARCHAR(32),
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT now(),
    finished_at       TIMESTAMPTZ,
    activated_at      TIMESTAMPTZ,
    activated_by      VARCHAR(32)
);

-- Un seul modèle actif à la fois : garanti par la base, pas seulement par le code.
CREATE UNIQUE INDEX IF NOT EXISTS idx_topics_one_active_model ON topics.model_versions (status) WHERE status = 'active';

-- --------------------------------------------------------
-- Tâches de fond : entraînement, assignation de tous les repos, évaluation. L'état vit en base : il survit à un redémarrage du service
-- (au démarrage, les tâches « running » sont marquées échouées).
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS topics.jobs (
    id            BIGSERIAL PRIMARY KEY,
    kind          VARCHAR(10)  NOT NULL CHECK (kind IN ('train', 'assign', 'evaluate')),
    model_id      BIGINT       REFERENCES topics.model_versions(id) ON DELETE CASCADE,
    status        VARCHAR(10)  NOT NULL DEFAULT 'queued' CHECK (status IN ('queued', 'running', 'done', 'failed', 'cancelled')),
    params        JSONB        NOT NULL DEFAULT '{}'::jsonb,
    progress      REAL         NOT NULL DEFAULT 0 CHECK (progress >= 0 AND progress <= 1),
    step          VARCHAR(60),                                      -- étape en cours (extraction, umap, clustering, ...)
    message       TEXT,
    requested_by  VARCHAR(32),
    requested_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),
    started_at    TIMESTAMPTZ,
    finished_at   TIMESTAMPTZ
);

CREATE INDEX IF NOT EXISTS idx_topics_jobs_status ON topics.jobs (status, requested_at);
CREATE INDEX IF NOT EXISTS idx_topics_jobs_model  ON topics.jobs (model_id);

-- Journal d'une tâche (une ligne par événement) : permet de suivre l'avancement depuis le site.
CREATE TABLE IF NOT EXISTS topics.job_events (
    id       BIGSERIAL PRIMARY KEY,
    job_id   BIGINT       NOT NULL REFERENCES topics.jobs(id) ON DELETE CASCADE,
    at       TIMESTAMPTZ  NOT NULL DEFAULT now(),
    level    VARCHAR(8)   NOT NULL DEFAULT 'info',
    message  TEXT         NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_topics_job_events_job ON topics.job_events (job_id, id);

-- --------------------------------------------------------
-- Topics d'une version : taille, mots-clés, nom choisi à la main, masquage (spam, topic sans sens) et centroïde (embedding e5, 768 dim).
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS topics.topics (
    model_id  BIGINT   NOT NULL REFERENCES topics.model_versions(id) ON DELETE CASCADE,
    topic_id  INTEGER  NOT NULL,
    size      INTEGER  NOT NULL,
    words     TEXT[]   NOT NULL DEFAULT '{}',
    label     TEXT,                                -- nom choisi à la main ; sinon on affiche les mots
    hidden    BOOLEAN  NOT NULL DEFAULT FALSE,     -- jamais proposé dans les recommandations
    centroid  vector(768),
    PRIMARY KEY (model_id, topic_id)
);

-- --------------------------------------------------------
-- Distribution de chaque repo sur les topics (pour la version donnée).
--   repo_assignments : un résumé par repo (topic principal, netteté, similarité au centroïde le plus proche)
--   repo_topics      : les N topics principaux avec leur probabilité (N = 20 par défaut), pour ne pas stocker 700 colonnes par repo
-- Un repo est à réassigner si son embedding est plus récent que assigned_at.
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS topics.repo_assignments (
    model_id       BIGINT        NOT NULL REFERENCES topics.model_versions(id) ON DELETE CASCADE,
    repository_id  VARCHAR(100)  NOT NULL REFERENCES github.repositories(id) ON DELETE CASCADE,
    top_topic      INTEGER,
    top_prob       REAL,
    entropy        REAL,
    max_cosine     REAL,                            -- similarité au centroïde le plus proche (confiance du rattachement)
    assigned_at    TIMESTAMPTZ   NOT NULL DEFAULT now(),
    PRIMARY KEY (model_id, repository_id)
);

CREATE INDEX IF NOT EXISTS idx_topics_assign_repo ON topics.repo_assignments (repository_id);

CREATE TABLE IF NOT EXISTS topics.repo_topics (
    model_id       BIGINT        NOT NULL,
    repository_id  VARCHAR(100)  NOT NULL,
    topic_id       INTEGER       NOT NULL,
    prob           REAL          NOT NULL CHECK (prob >= 0 AND prob <= 1),
    PRIMARY KEY (model_id, repository_id, topic_id),
    FOREIGN KEY (model_id, repository_id) REFERENCES topics.repo_assignments (model_id, repository_id) ON DELETE CASCADE
);

-- Repos les plus représentatifs d'un topic (exploration, recommandations par topic).
CREATE INDEX IF NOT EXISTS idx_topics_repo_topics_topic ON topics.repo_topics (model_id, topic_id, prob DESC);

-- --------------------------------------------------------
-- Évaluations hors-ligne d'une version (recall@k, NDCG, couverture, diversité... contre les baselines) : une ligne par exécution.
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS topics.evaluations (
    id          BIGSERIAL PRIMARY KEY,
    model_id    BIGINT       NOT NULL REFERENCES topics.model_versions(id) ON DELETE CASCADE,
    job_id      BIGINT       REFERENCES topics.jobs(id) ON DELETE SET NULL,
    kind        VARCHAR(30)  NOT NULL,
    params      JSONB        NOT NULL DEFAULT '{}'::jsonb,
    metrics     JSONB        NOT NULL DEFAULT '{}'::jsonb,
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_topics_evaluations_model ON topics.evaluations (model_id, created_at DESC);

-- --------------------------------------------------------
-- Journal des prédictions (métriques de service : volume et latence par version). Le modèle peut être supprimé sans perdre le journal.
-- --------------------------------------------------------
CREATE TABLE IF NOT EXISTS topics.prediction_log (
    id               BIGSERIAL PRIMARY KEY,
    model_id         BIGINT       REFERENCES topics.model_versions(id) ON DELETE SET NULL,
    login            VARCHAR(39),
    n_profile_repos  INTEGER,
    k                INTEGER,
    latency_ms       REAL,
    created_at       TIMESTAMPTZ  NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_topics_prediction_log_at ON topics.prediction_log (created_at);
