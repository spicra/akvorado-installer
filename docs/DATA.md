# Хранение и очистка данных

## Где хранятся данные

Akvorado пишет потоки в ClickHouse в четыре таблицы:

| Таблица | Что внутри | Срок хранения по умолчанию в установщике |
|---|---|---|
| `flows` | сырые потоки | N дней (вы задаёте при установке) |
| `flows_1m0s` | агрегаты по минутам | 90 дней |
| `flows_5m0s` | агрегаты по 5 минут | 90 дней |
| `flows_1h0m0s` | агрегаты по часам | 90 дней |

Веб-интерфейс сам выбирает таблицу по выбранному периоду: чем длиннее период, тем крупнее агрегаты. Поэтому ошибочные данные нужно удалять **из всех четырёх таблиц**, иначе на длинных периодах они останутся.

Kafka хранит поток только как буфер (по умолчанию 1 день), это не архив.

## Автоматическая очистка

Данные удаляются сами по TTL. Для каждой таблицы задано: запись живёт `TimeReceived + ttl`.

- Таблицы разбиты на партиции. Размер партиции равен `ttl / max-partitions` (по умолчанию 50 партиций): для 7 дней это около 3,4 часа.
- Включена настройка `ttl_only_drop_parts`: ClickHouse удаляет партицию целиком, когда **все** её записи просрочены. Поэтому реально данные живут до `ttl` плюс размер одной партиции, а проверка выполняется периодически (по умолчанию раз в несколько часов). Старые данные могут задержаться на несколько часов, это нормально.
- Место на диске освобождается после удаления партиций.

### Изменить срок хранения

В `/opt/akvorado/config/akvorado.yaml`:

```yaml
clickhouse:
  resolutions:
    - interval: 0       # сырые потоки
      ttl: 336h         # 14 дней
    - interval: 1m
      ttl: 2160h        # 90 дней
    - interval: 5m
      ttl: 2160h
    - interval: 1h
      ttl: 2160h
```

Затем перезапустите orchestrator, он обновит TTL таблиц:

```bash
cd /opt/akvorado/docker
sudo docker compose -f docker-compose.yml restart akvorado-orchestrator
sudo docker compose -f docker-compose.yml logs --tail=30 akvorado-orchestrator | grep -i ttl
```

В логе должны появиться строки `updating TTL of ...`. Размер существующих партиций не меняется, он задаётся при создании таблицы.

**Осторожно:** уменьшение TTL удаляет данные старше нового срока, это необратимо. Увеличение удалённое не вернёт.

## Удалить данные за период

### Скриптом

```bash
sudo akvorado-manage data                                                   # что и сколько хранится
sudo akvorado-manage purge "2026-12-05 21:00:00" "2026-12-06 02:00:00"      # период, время UTC
sudo akvorado-manage purge all                                              # всё
```

Скрипт показывает, сколько записей будет удалено в каждой таблице, и просит подтверждение (`yes`, а для `purge all` слово `DELETE`).

### Время в UTC

В базе время хранится в UTC, веб-интерфейс показывает время вашего браузера. Пример: интервал 04:12–10:12 в часовом поясе UTC+2 это `2026-12-06 02:12:00` — `2026-12-06 08:12:00` в UTC. Конец периода в `purge` не включается. Удаляйте с небольшим запасом по краям, чтобы не оставить кусок плохих данных.

Текущее время сервера и часовой пояс ClickHouse:
```bash
cd /opt/akvorado/docker
sudo docker compose -f docker-compose.yml exec -T clickhouse clickhouse-client --query "SELECT now(), timezone()"
```

### Вручную

```bash
cd /opt/akvorado/docker
CH="sudo docker compose -f docker-compose.yml exec -T clickhouse clickhouse-client"
for t in flows flows_1m0s flows_5m0s flows_1h0m0s; do
  $CH --mutations_sync=2 --query "ALTER TABLE $t DELETE WHERE TimeReceived >= toDateTime('2026-12-05 21:00:00', 'UTC') AND TimeReceived < toDateTime('2026-12-06 02:00:00', 'UTC')"
done
```

Полная очистка таблицы без возможности отката:
```bash
$CH --query "TRUNCATE TABLE flows"      # и так же для flows_1m0s, flows_5m0s, flows_1h0m0s
```

`ALTER ... DELETE` переписывает части данных, поэтому на больших объёмах может занять минуты и создать нагрузку на диск. Лучше выполнять в спокойное время. Метод `TRUNCATE` быстрый.

## Объём на диске

```bash
$CH --query "SELECT table, formatReadableSize(sum(bytes_on_disk)) AS size, sum(rows) AS rows FROM system.parts WHERE active AND database = 'default' GROUP BY table ORDER BY sum(bytes_on_disk) DESC"
```

## Типичный случай: исправили семплирование

Если коэффициент был неверным, старые записи остаются завышенными или заниженными. Исправлять их нельзя, только удалить:

1. Исправьте семплирование на экспортёре и в `outlet.yaml` (см. README и [TROUBLESHOOTING](TROUBLESHOOTING.md)).
2. Подождите, пока новые данные придут с верным коэффициентом.
3. Удалите данные за период с неверным коэффициентом командой `purge`, от начала проблемы до момента исправления (с запасом).
