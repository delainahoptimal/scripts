
```bash
chmod +x migrate-postgres.sh

PG_PASSWORD='SOURCE_DB_PASSWORD' ./migrate-postgres.sh migrate \
  --source-db YOUR_SOURCE_DATABASE \
  --source-user YOUR_SOURCE_DB_USER \
  --destination-db YOUR_DESTINATION_DATABASE \
  --destination-user YOUR_DESTINATION_DB_USER \
  --destination-password 'DESTINATION_DB_PASSWORD' \
  --ssh-target YOUR_SSH_USER@YOUR_NEW_VPS \
  --replace
```


```bash
sudo grep -E '^DB_(USER|PASSWORD)=' /srv/delainah/staging/backend/.env
sudo grep -E '^DB_(USER|PASSWORD)=' /srv/delainah/production/backend/.env
```


```bash
sudo grep -E '^DB_(USER|NAME)=' /srv/delainah/staging/backend/.env
sudo grep -E '^DB_(USER|NAME)=' /srv/delainah/production/backend/.env
```
