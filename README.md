# akvorado-installer

Установщик и менеджер для [Akvorado](https://github.com/akvorado/akvorado), коллектора NetFlow/IPFIX/sFlow, на **Ubuntu 24.04**. Один bash-скрипт ставит стек в Docker, настраивает вход по паролю и потом помогает им управлять.

> Неофициальный проект, не связан с авторами Akvorado. Сам Akvorado распространяется по лицензии AGPL-3.0 и скачивается скриптом из официальных релизов. Лицензия этого репозитория (MIT) относится только к скрипту.

## Что делает скрипт

- Ставит Docker Engine и Compose, скачивает quickstart Akvorado **2026.12.0** и закрепляет проверенные версии образов.
- Закрепляет ClickHouse **24.8.14.39** и перед запуском проверяет, что он работает на вашем CPU (в том числе без AVX/AVX2).
- Настраивает приём потока: IPFIX, NetFlow v5/v9 или sFlow, нужный UDP-порт и адрес прослушивания.
- Ограничивает приём потока адресом экспортёра (правило `DOCKER-USER` и systemd-сервис).
- Включает **Basic Auth** для всего веб-порта 8081 (bcrypt, до 20 пользователей).
- Настраивает SNMP-обогащение (имена роутера и интерфейсов) и семплирование.
- Подключает **GeoIP (IPinfo)**: страны и номера AS (`SrcAS`, `DstAS`) определяются по бесплатным базам.
- Задаёт срок хранения: сырые потоки N дней, агрегаты 90 дней.
- После установки управляет пользователями и данными: добавить, сменить пароль, удалить, посмотреть объём, удалить данные за период.

## Требования

| | |
|---|---|
| ОС | Ubuntu 24.04 LTS, запуск от root |
| CPU | x86-64 с SSE4.2 (AVX не нужен) |
| Память и диск | от 4 ГБ RAM и 15 ГБ свободного места |
| Сеть | доступ к `download.docker.com`, `github.com`, `quay.io` и Docker Hub |
| LXC (Proxmox) | включите Nesting и Keyctl |

## Быстрый старт

Сначала прочитайте скрипт: он запускается от root и меняет систему.

```bash
git clone https://github.com/spicra/akvorado-installer.git
cd akvorado-installer
less akvorado.sh
sudo bash akvorado.sh install
```

Или без git:
```bash
curl -fsSLO https://raw.githubusercontent.com/spicra/akvorado-installer/main/akvorado.sh
sudo bash akvorado.sh install
```

Скрипт задаёт вопросы (в скобках значение по умолчанию, его можно принять клавишей Enter):

| Вопрос | Куда попадает |
|---|---|
| Каталог установки (`/opt/akvorado`) | сюда распаковывается quickstart; существующий каталог скрипт **не перезаписывает** |
| IP сервера для приёма Flow | публикация UDP-порта в `docker-compose.yml`; `0.0.0.0` значит все интерфейсы |
| Тип потока: IPFIX, NetFlow или sFlow | декодер в `inlet.yaml` |
| Версия NetFlow (5 или 9) | конфиги не меняет: декодер определяет версию сам |
| UDP-порт (IPFIX 4739, NetFlow 2055, sFlow 6343) | `inlet.yaml`, `docker-compose.yml`, firewall |
| Срок хранения сырых потоков, дни | TTL в `akvorado.yaml`; агрегаты 1m/5m/1h хранятся 90 дней |
| IP экспортёра | firewall и ключ SNMP; `*` значит принимать с любого адреса |
| Пользователи веб-интерфейса, пароли | bcrypt-хеши в `docker-compose.yml` |
| SNMP community | `outlet.yaml`; пусто значит SNMP выключен |
| Режим семплирования | `default-sampling-rate` или `override-sampling-rate` в `outlet.yaml` |

Журнал установки: `/var/log/install-akvorado-<тип>.log`. Пароли в журнал не пишутся.

Когда установка закончится, веб-интерфейс доступен по `http://<IP сервера>:8081/`.

## Управление после установки

После успешного `install` скрипт копирует себя в `/usr/local/sbin/akvorado-manage`:

```bash
sudo akvorado-manage          # меню
```

То же командами:

```bash
sudo akvorado-manage list                  # список пользователей
sudo akvorado-manage add ivan              # добавить пользователя
sudo akvorado-manage passwd ivan           # сменить пароль
sudo akvorado-manage del ivan              # удалить пользователя
sudo akvorado-manage enable admin          # включить пароль на уже работающем Akvorado
sudo akvorado-manage data                  # объём и период данных
sudo akvorado-manage purge "2026-12-05 21:00:00" "2026-12-06 02:00:00"   # удалить данные за период (UTC)
sudo akvorado-manage purge all             # удалить все данные потоков
```

Если Akvorado стоит не в `/opt/akvorado`, добавьте `INSTALL_DIR=/путь`: `sudo INSTALL_DIR=/путь/akvorado akvorado-manage list`.

- Пароль может быть любой длины от 1 до 72 байт (ограничение bcrypt), но для порта, доступного извне, берите длинный.
- Перед каждым изменением скрипт сохраняет `docker-compose.yml.bak`. Перезапускаются только `akvorado-console` и `traefik`, остальной стек не трогается.
- `enable` подходит, если Akvorado поставлен quickstart'ом без паролей: интерфейс по умолчанию открыт всем и считает любого посетителя пользователем `alfred`.
- Времена в `purge` указываются в **UTC**, веб-интерфейс показывает их в часовом поясе браузера. Подробности и ручные команды: [docs/DATA.md](docs/DATA.md).

## Семплирование: частая причина «безумных» цифр

Akvorado умножает байты на коэффициент семплирования. Если коэффициент не совпадает с реальным, графики врут в сотни раз.

- Режимы 1 и 2 (`default-sampling-rate`) работают, только если экспортёр не передал коэффициент сам. Режим 3 (`override-sampling-rate`) заменяет коэффициент из пакета.
- sFlow всегда передаёт коэффициент в пакете.
- **MikroTik:** `sampling-interval` значит «сколько пакетов брать подряд», а `sampling-space` «сколько пропустить». Для 1:500 нужно:
  ```
  /ip traffic-flow set packet-sampling=yes sampling-interval=1 sampling-space=499
  ```
  Значения `interval=500, space=1` означают, что берутся почти все пакеты, а Akvorado всё равно умножает на 500. Проверочный запрос есть в [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md).
- На MikroTik RouterOS v6 коэффициент передаётся неверно, используйте `override`. Для v7 это нужно только до версии 7.10.
- MikroTik отдаёт NetFlow/IPFIX, а не sFlow.

## Страны и номера AS (SrcAS, DstAS)

Akvorado берёт номер AS из первого источника, который вернул ненулевое значение: данные самого потока (`flow`), BGP-маршруты (`routing`, через BMP) и базы GeoIP (`networks`). Большинство роутеров, в том числе MikroTik, номера AS в потоке не передают, а BMP по умолчанию не настроен, поэтому на практике AS берутся из GeoIP.

Установщик запускает сервис `geoip` (файл `docker-compose-ipinfo.yml` из quickstart), он скачивает базы `country` и `asn` в общий том и обновляет их раз в 48 часов. После запуска перезапускается `akvorado-outlet`, чтобы он их прочитал. Если AS не видны:

```bash
cd /opt/akvorado/docker
sudo docker compose -p docker -f docker-compose.yml -f docker-compose-ipinfo.yml ps geoip
sudo docker compose -p docker -f docker-compose.yml -f docker-compose-ipinfo.yml logs --tail=20 geoip
```
В логе должны быть строки `asn.mmdb database downloaded` или `up-to-date`. Ошибка HTTP при скачивании означает проблему с сетью или токеном. Новые записи получают AS после перезапуска `akvorado-outlet`, старые не меняются. IPinfo определяет только публичные адреса: для частных AS не будет.

**Если базы скачать не удалось** (нет доступа к `ipinfo.io`, ограничение токена), установка не прерывается: сервис `geoip` остаётся запущенным со статусом `unhealthy`, а скрипт выводит предупреждение. Akvorado при этом работает, потоки собираются, но страны и AS пустые. Следующая попытка скачивания будет только через **48 часов**, чтобы не ждать:

```bash
cd /opt/akvorado/docker
G="sudo docker compose -p docker -f docker-compose.yml -f docker-compose-ipinfo.yml"
$G logs --tail=20 geoip      # причина ошибки
$G restart geoip             # новая попытка скачивания
$G ps geoip                  # должно стать healthy
```
Когда базы появятся, outlet подхватит их сам (он следит за файлами); если нет, перезапустите `akvorado-outlet`.

Свой токен IPinfo (платный аккаунт) или MaxMind: создайте файл `/opt/akvorado/docker/.env` с `IPINFO_TOKEN=...` (для MaxMind, `GEOIPUPDATE_ACCOUNT_ID` и `GEOIPUPDATE_LICENSE_KEY`, см. `docker-compose-maxmind.yml` и комментарии в `config/outlet.yaml`), затем пересоздайте сервис `geoip`.

## Что-то не работает

[docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): пошаговая диагностика от «пакеты доходят?» до «потоки отбрасываются», включая SNMP, семплирование и перезапуск после перезагрузки сервера.

## Известные ограничения

- Скрипт рассчитан на **новую установку**. Менять настройки уже установленного Akvorado им нельзя (кроме пользователей и данных).
- **GeoIP:** используются бесплатные базы IPinfo (`country`, `asn`) с общим токеном из quickstart Akvorado. Для своего токена или MaxMind см. раздел «Страны и номера AS».
- **Порт 10179 (BMP) публикуется на всех интерфейсах** и не защищён паролем. Если BMP не нужен, закройте его firewall'ом.
- Веб-интерфейс работает по **HTTP**, пароль идёт без шифрования. Открывайте порт 8081 только в доверенной сети или через VPN либо поставьте TLS самостоятельно.
- Закреплены версии Akvorado 2026.12.0 и ClickHouse 24.8.14.39. Для других версий проверок нет.
- Правило firewall для потока создаётся один раз. Если сменить экспортёр позже, нужно поправить `/usr/local/sbin/akvorado-flow-firewall`.

## Статус проверки

Автоматически проверено (с заглушками для Docker, apt и systemd; правка конфигов и `docker compose config` выполнялись по-настоящему):

- синтаксис и `shellcheck`;
- генерация конфигов в сценариях sFlow, IPFIX и NetFlow v5, с SNMP и без, с разными портами и сроками хранения;
- работа Basic Auth на настоящем Traefik: без пароля 401, с верным паролем 200;
- управление пользователями и валидация команд очистки данных.

Не проверено автоматически: полный прогон на чистой Ubuntu 24.04 с настоящим Docker, запросы к живому ClickHouse и приём реального потока. Если вы запустили скрипт на своём сервере, дайте знать через issue: версия ОС, тип экспортёра, результат.

## Лицензия

MIT, см. [LICENSE](LICENSE).
