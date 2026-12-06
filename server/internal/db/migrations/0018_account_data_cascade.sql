-- Account data goes with its account row (review round 2, deploy minor). During a deploy's
-- overlap the previous build still serves, and its Delete Account knows nothing of 0017's
-- tables: its DELETE FROM accounts failed on their foreign keys once an account had history or
-- settings. With ON DELETE CASCADE that delete takes them along. The current build still
-- deletes them itself first (devices.DeleteAccountData), so nothing else changes.
ALTER TABLE account_settings DROP CONSTRAINT account_settings_account_id_fkey,
    ADD CONSTRAINT account_settings_account_id_fkey FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE;
ALTER TABLE history_logs DROP CONSTRAINT history_logs_account_id_fkey,
    ADD CONSTRAINT history_logs_account_id_fkey FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE;
ALTER TABLE history_records DROP CONSTRAINT history_records_account_id_fkey,
    ADD CONSTRAINT history_records_account_id_fkey FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE;
ALTER TABLE history_forgotten DROP CONSTRAINT history_forgotten_account_id_fkey,
    ADD CONSTRAINT history_forgotten_account_id_fkey FOREIGN KEY (account_id) REFERENCES accounts (id) ON DELETE CASCADE;
