import os

from _role_utils import ensure_login_role, grant_db_connect, revoke_all_schemas, grant_schema_read_only, grant_schema_dml

TOPICS_DB_USER = os.getenv("TOPICS_DB_USER", "github_topics")
TOPICS_DB_PASSWORD = os.getenv("TOPICS_DB_PASSWORD", "topics_password_change_me")
POSTGRES_DB = os.getenv("POSTGRES_DB", "github_data")


def apply(conn) -> None:
    """Crée et configure l'utilisateur du service de topics (GitRepoTopics).

    Lecture seule sur les repos, les embeddings et les profils GitHub ; lecture/écriture sur son propre schéma `topics`
    (créé par 06_schema_topics.sql). Aucun droit DDL, aucun accès à `monitoring`, `analyzer` ni `public` : l'authentification
    passe par l'API de l'analyseur, pas par sa base.
    """
    with conn.cursor() as cur:
        ensure_login_role(cur, TOPICS_DB_USER, TOPICS_DB_PASSWORD)
        grant_db_connect(cur, POSTGRES_DB, TOPICS_DB_USER)
        revoke_all_schemas(cur, TOPICS_DB_USER)
        grant_schema_read_only(cur, "github", TOPICS_DB_USER)
        grant_schema_read_only(cur, "embedding", TOPICS_DB_USER)
        grant_schema_read_only(cur, "profiles", TOPICS_DB_USER)
        grant_schema_dml(cur, "topics", TOPICS_DB_USER)
