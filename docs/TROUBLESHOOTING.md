# Диагностика: в веб-интерфейсе нет потоков

Ищите по цепочке: **экспортёр → сеть и firewall → inlet → outlet → ClickHouse**. Во всех командах предполагается, что Akvorado в `/opt/akvorado`, порт потока `4739` и IP экспортёра `192.168.1.1`. Подставьте свои значения.

## 1. Пакеты доходят до сервера?

```bash
sudo tcpdump -ni any udp port 4739 -c 10
```

Пусто значит проблема на экспортёре или в сети: проверьте адрес и порт получателя.

## 2. Что видит Akvorado

```bash
cd /opt/akvorado/docker
M=http://127.0.0.1:8080/api/v0
curl -s $M/inlet/metrics  | grep '^akvorado_inlet_flow_input_udp_packets_total'
curl -s $M/outlet/metrics | grep -E '^akvorado_outlet_(core_(received_raw_flows|forwarded_flows|flows_errors)|flow_decoder_netflow_records)'
sudo iptables -nvL DOCKER-USER
sudo docker compose -f docker-compose.yml exec -T clickhouse clickhouse-client --query "SELECT count(), max(TimeReceived) FROM default.flows"
sed -n '/^metadata:/,$p' ../config/outlet.yaml      # перед публикацией вывода скройте SNMP community
```

| Что видно | Причина |
|---|---|
| tcpdump видит пакеты, счётчик inlet пустой | firewall (растёт счётчик `DROP` в `DOCKER-USER`) или не тот IP/порт |
| `flows_errors_total{error="metadata missing"}` | SNMP не отвечает или неверный community |
| `sampling rate missing` | экспортёр не передаёт коэффициент семплирования |
| `input and output interfaces missing` | в записи нет интерфейсов; SNMP это не исправит, другие записи при этом сохраняются |
| только `OptionsTemplate`, нет `DataFlowSet` | экспортёр не отправляет сами потоки |
| `forwarded_flows_total` растёт, в базе 0 | смотрите логи `akvorado-outlet` и `clickhouse` |

## 3. SNMP

Akvorado берёт имена роутера и интерфейсов по SNMP. Без них потоки отбрасываются (`metadata missing`).

```bash
sudo apt install -y snmp
snmpget  -v2c -c COMMUNITY 192.168.1.1 1.3.6.1.2.1.1.5.0                # имя устройства
snmpwalk -v2c -c COMMUNITY 192.168.1.1 1.3.6.1.2.1.31.1.1.1.1           # интерфейсы
```

`Timeout` значит SNMP выключен, не тот community или доступ закрыт firewall'ом роутера для адреса сервера.

MikroTik:
```
/snmp set enabled=yes
/snmp community print
/snmp community set [find name=public] addresses=<IP сервера>/32
/ip firewall filter print where chain=input
```

Если SNMP не нужен, оставьте community пустым при установке: скрипт добавит статические данные (`exporter`/`unknown`), иначе Akvorado отбросил бы все потоки.

## 4. Ошибки в outlet.yaml

Настройки в `/opt/akvorado/config/outlet.yaml` должны быть ключами, а не элементами списка:

```yaml
core:
  interface-classifiers:
    - ClassifyInternal()
  default-sampling-rate: 1          # так: без дефиса, с отступом в два пробела
```

Строка `- default-sampling-rate: 100` (с дефисом) попадает в список классификаторов и ломает конфигурацию. Проверка перед перезапуском:

```bash
cd /opt/akvorado/docker
sudo docker compose -f docker-compose.yml run --rm --no-deps akvorado-orchestrator orchestrator --check /etc/akvorado/akvorado.yaml
sudo docker compose -f docker-compose.yml restart akvorado-orchestrator
sudo docker compose -f docker-compose.yml restart akvorado-outlet
```

## 5. После перезагрузки сервера outlet не стартует

Ошибки вида `unable to fetch configuration file ... akvorado-orchestrator ... connection refused / no such host` в логе `akvorado-outlet` означают, что orchestrator ещё не запущен или упал. Сразу после загрузки они могут быть временными.

```bash
cd /opt/akvorado/docker
sudo docker compose -f docker-compose.yml ps -a
sudo docker compose -f docker-compose.yml logs --tail=40 akvorado-orchestrator
sudo docker compose -f docker-compose.yml up -d --wait --wait-timeout 300
sudo systemctl is-enabled docker
```

Если orchestrator не стартует, смотрите его лог и `kafka`, `clickhouse`, `redis`: он от них зависит.

## 6. Потоки есть, но цифры нереальные

Скорее всего, неверный коэффициент семплирования. Сравните сырой и пересчитанный трафик за последние 10 минут:

```bash
sudo docker compose -f docker-compose.yml exec -T clickhouse clickhouse-client --query "
SELECT SamplingRate, count() AS flows,
       round(sum(Bytes)*8/600/1e6) AS raw_mbps,
       round(sum(Bytes*SamplingRate)*8/600/1e6) AS scaled_mbps
FROM default.flows WHERE TimeReceived > now() - INTERVAL 10 MINUTE
GROUP BY SamplingRate"
```

Сравните `raw_mbps` с реальной нагрузкой на роутере (`/interface monitor-traffic`).

| Результат | Причина |
|---|---|
| `SamplingRate` 500, `raw_mbps` близок к реальному трафику | экспортёр не семплирует, а Akvorado умножает на 500 |
| `SamplingRate` 500, `raw_mbps` в сотни раз меньше реального | семплирование работает, ищите в другом месте |
| `SamplingRate` 1 или 100, хотя на роутере другое значение | коэффициент берётся из `outlet.yaml` (`override-sampling-rate` или `default-sampling-rate`) |

Для MikroTik 1:500 это `sampling-interval=1 sampling-space=499` (подробнее в README). Если трафик небольшой (сотни Мбит/с), можно отключить семплирование совсем: `packet-sampling=no` на роутере и `override-sampling-rate: 1` в `outlet.yaml`.

`scaled_mbps` может быть в 2–3 раза больше реального трафика: при `interfaces=all` пакет попадает в потоки на входе и на выходе.

Старые записи с неверным коэффициентом исправить нельзя, их можно только удалить: [DATA.md](DATA.md).

## 7. Не видны SrcAS и DstAS (и страны)

Номер AS Akvorado берёт из потока, из BMP-маршрутов или из баз GeoIP. MikroTik и многие другие роутеры AS в потоке не передают, поэтому нужны базы GeoIP.

```bash
cd /opt/akvorado/docker
G="sudo docker compose -p docker -f docker-compose.yml -f docker-compose-ipinfo.yml"
$G ps geoip
$G logs --tail=20 geoip
```

| Что видно | Причина и действие |
|---|---|
| сервис `geoip` не найден или не запущен | `$G up -d --wait geoip`, затем `sudo docker compose -p docker restart akvorado-outlet` |
| в логе `Failed to download ... (HTTP error ...)` | нет доступа к `ipinfo.io` или проблема с токеном; следующая попытка сама только через 48 часов, ускорить: `$G restart geoip` |
| база скачана, а AS всё равно пусты | перезапустите `akvorado-outlet`; AS не определяется для частных адресов |

Новые записи получают AS после перезапуска outlet, старые остаются без AS.

## 8. Если ничего не помогло

Откройте issue и приложите (с закрытыми community, паролями и публичными адресами):
- вывод шага 2 целиком;
- `sudo docker compose -f docker-compose.yml ps -a`;
- `sudo docker compose -f docker-compose.yml logs --tail=50 akvorado-outlet akvorado-inlet`;
- модель и версию экспортёра.
