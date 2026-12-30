{-# LANGUAGE QuasiQuotes #-}

module Simplex.Messaging.Agent.Store.SQLite.Migrations.M20261230_message_indexes where

import Database.SQLite.Simple (Query)
import Database.SQLite.Simple.QQ (sql)

m20261230_message_indexes :: Query
m20261230_message_indexes =
  [sql|
DROP INDEX idx_messages_conn_id_internal_snd_id;
CREATE UNIQUE INDEX idx_messages_conn_id_internal_snd_id ON messages(conn_id, internal_snd_id);

DROP INDEX idx_messages_conn_id_internal_rcv_id;
CREATE UNIQUE INDEX idx_messages_conn_id_internal_rcv_id ON messages(conn_id, internal_rcv_id);

DROP INDEX idx_rcv_messages_conn_id_internal_id;
CREATE UNIQUE INDEX idx_rcv_messages_conn_id_internal_id ON rcv_messages(conn_id, internal_id);

DROP INDEX idx_snd_messages_conn_id_internal_id;
CREATE UNIQUE INDEX idx_snd_messages_conn_id_internal_id ON snd_messages(conn_id, internal_id);
  |]

down_m20261230_message_indexes :: Query
down_m20261230_message_indexes =
  [sql|
DROP INDEX idx_messages_conn_id_internal_snd_id;
CREATE INDEX idx_messages_conn_id_internal_snd_id ON messages(conn_id, internal_snd_id);

DROP INDEX idx_messages_conn_id_internal_rcv_id;
CREATE INDEX idx_messages_conn_id_internal_rcv_id ON messages(conn_id, internal_rcv_id);

DROP INDEX idx_rcv_messages_conn_id_internal_id;
CREATE INDEX idx_rcv_messages_conn_id_internal_id ON rcv_messages(conn_id, internal_id);

DROP INDEX idx_snd_messages_conn_id_internal_id;
CREATE INDEX idx_snd_messages_conn_id_internal_id ON snd_messages(conn_id, internal_id);
  |]
