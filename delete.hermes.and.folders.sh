sudo rm -r hermes-compose
sudo rm -r .hermes
docker rm -f $(docker ps -aq --filter name=hermes)
docker system prune -af --volumes
docker compose down --remove-orphans