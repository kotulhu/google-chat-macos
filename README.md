# Google Chat Client (Unofficial)

A native macOS client for Google Chat, built with SwiftUI. This is an alternative to the official PWA, designed to be lightweight, fast, and fully compatible with the Google Chat REST API.

[Запуск и настройка на русском](#setup-ru) · [Setup in English](#getting-started)

## Important Disclaimer

**This application is an independent, open-source project.** It is **not** affiliated with, endorsed by, or supported by Google Inc. All product names, logos, and brands are property of their respective owners.

## Features

- **Native macOS Experience:** Built with SwiftUI, notifications, drag & drop, and a native look & feel.

- **Chats & Spaces:**
  - View and manage all your chats; sort by recent activity.
  - **Pinned messages** use [Google Chat messagePins](https://developers.google.com/workspace/chat/api/reference/rest/v1/spaces.messagePins). Use the pin in the header or right-click a message. Grant `chat.spaces.pins` at sign-in to pin or unpin. Settings → Polling controls the cache (10 minutes by default).
  - **Pinned chats** keep important conversations on top.
  - Resume at the read boundary, see the unread count and jump to the latest message with the floating arrow.
  - Filter chats by name; create new chats and start direct messages from the sidebar.
  - **Member management** for groups: add/remove members and leave a chat.

- **Messaging:**
  - Send and receive text messages with inline images and files.
  - **Mentions** via `@` with autocomplete.
  - **Quoting:** quote any message (context menu) — the original is highlighted and scroll-to-origin is supported.
  - **Edit and delete** your own messages.
  - **Older history:** a "load previous messages" button at the top of the feed pages backwards through the entire conversation.

- **Reactions:**
  - Full reaction picker (Unicode 16.0, ~1900 emojis across 9 categories) with **search**.
  - Quick-reaction menu with recently used emojis; live counts and per-user lists.

- **Custom Emojis (optional, org-level):**
  - Add your own icons from the message context menu ("Add icon…"), including animated GIFs and WebP – resized/transcoded automatically.
  - Requires the **`chat.customemojis` scope** (Developer Preview), a Google Workspace domain and the feature enabled by the admin.

- **Local archive & HTML export:**
  - Messages of every chat you open are merged into a local archive (Application Support), together with downloaded attachments.
  - One-click **export** of the current chat or of *all* archived chats to a `index.html + attachments/` folder:
    - images inline (`<img>`), videos with an embedded player (`<video>`), other files as links;
    - detected URLs become clickable links, reactions and quotes are preserved;
    - very long histories are split into numbered parts (`part_2.html`, …) automatically;
    - works offline for everything already archived; missing attachments are fetched when online.

- **Notifications:** native macOS notifications for new messages (deduplicated), unread badge refresh in the background.

- **Direct-message polish:** pending DM request banner, email-resolution of display names, avatar images.

## Getting Started

Use macOS 14.7 or later, Xcode 16.2 (tested), an Apple signing identity and a Google Workspace Business or Enterprise account with [Chat](https://chat.google.com/) enabled. Keep the following settings in the **same Google Cloud project**. Reuse the existing project and OAuth client if you already have them.

1. [Select or create a project](https://console.cloud.google.com/projectselector2/home/dashboard). Enable the [Google Chat API](https://console.cloud.google.com/apis/library/chat.googleapis.com) and [People API](https://console.cloud.google.com/apis/library/people.googleapis.com). Both Polling and Space Events use the Chat API. Skip Pub/Sub and Workspace Events API setup.
2. Open [Chat API → Configuration](https://console.cloud.google.com/apis/api/chat.googleapis.com/hangouts-chat). Enter an app name, HTTPS avatar URL and description using the [field examples below](#chat-fields). Leave **Enable interactive features** off for this client. Save the configuration. [Google's Chat setup guide](https://developers.google.com/workspace/chat/configure-chat-api) explains these fields.
3. Set up [Google Auth Platform → Branding](https://console.cloud.google.com/auth/branding) with an app name, support email and developer contact email. Under [Audience](https://console.cloud.google.com/auth/audience), choose **Internal** for your own organization when available. For **External** in **Testing**, add the sign-in account under **Test users**. Under [Data Access](https://console.cloud.google.com/auth/scopes), select **Add or remove scopes**, add the [full scope list](#oauth-scopes), then update and save. [Google OAuth setup](https://developers.google.com/workspace/guides/configure-oauth-consent).
4. Open `GoogleChat.xcodeproj`. In the GoogleChat target under **Signing & Capabilities**, choose your Team and an Apple Development certificate. Check the Bundle Identifier (default `khtulhu.GoogleChat`). If you change it, update the keychain group in [GoogleChat.entitlements](GoogleChat.entitlements) to match, keeping `$(AppIdentifierPrefix)`.
5. Under [Clients](https://console.cloud.google.com/auth/clients), select **Create client → iOS**. Enter the exact Xcode bundle ID and copy the Client ID. [Google Sign-In for macOS](https://developers.google.com/identity/sign-in/ios/start-integrating) uses the iOS client type and requires signing for Keychain access.
6. Follow the [shared configuration example](#local-config) below. Run the copy command from the repository root, edit both values in `GoogleChat/Config/GoogleChat.local.xcconfig`, then choose **GoogleChat → My Mac** in Xcode. Wait for Swift Package Manager and press **⌘R**.
7. Open **Settings** with **⌘,**. Verify **OAuth Client ID** matches the local file. A previously saved value takes precedence. **Reversed Client ID** is read-only. The URL scheme in [Info.plist](Info.plist) is registered at build time, so rebuild after changing the ID. **Display name** is optional and local. Sign in with the authorized account, grant permissions and check that chats load. Allow notifications in macOS if desired.
8. In **Settings → Polling**, choose **Polling** (default, open chat every 5 seconds) or **Space Events** (open chat changes every 10 seconds). The first 15 sidebar rows are checked every 30 or 60 seconds respectively. Lower rows are checked every 5 minutes. Inactivity over one month or one year takes priority, raising the interval to 10 or 15 minutes respectively. You can adjust these values or disable adaptive checks. Push is planned.

<a id="setup-ru"></a>
## Первый запуск на Mac

Понадобятся macOS 14.7 или новее, Xcode (проверено на 16.2), учётная запись Apple для подписи и рабочий аккаунт Google Workspace Business или Enterprise с доступом к [Google Chat](https://chat.google.com/). Сначала проверьте, что под этим аккаунтом открываются чаты в браузере.

### 1. Включите два API в Google Cloud

[Выберите существующий проект или создайте новый](https://console.cloud.google.com/projectselector2/home/dashboard). При каждом переходе проверяйте название проекта в верхней панели. Весь запуск настраивается в одном проекте.

| Где открыть | Что сделать | Для чего |
| --- | --- | --- |
| [Google Chat API](https://console.cloud.google.com/apis/library/chat.googleapis.com) | Нажмите **Enable** | Чаты, сообщения, реакции, статусы чтения и события |
| [People API](https://console.cloud.google.com/apis/library/people.googleapis.com) | Нажмите **Enable** | Имена, контакты, фото и поиск сотрудников |

Если видите **Manage**, API уже включён. Для текущих режимов пропустите настройку Cloud Pub/Sub, Workspace Events API и платёжного аккаунта для Push.

<a id="chat-fields"></a>
### 2. Заполните настройки Google Chat API

Откройте [Google Chat API → Configuration](https://console.cloud.google.com/apis/api/chat.googleapis.com/hangouts-chat). В разделе **Application info** заполните поля. Примеры приведены для нового проекта.

| Поле | Что ввести |
| --- | --- |
| App name | `MacChat` |
| Avatar URL | Прямую HTTPS-ссылку на доступный квадратный PNG или JPEG. Google рекомендует размер от 256 × 256 пикселей. Откройте ссылку без авторизации и проверьте, что видна сама картинка. |
| Description | `Native chat client for macOS` |
| Enable interactive features | Оставьте выключенным. Клиент обращается к API от имени пользователя, входящий адрес сервера не требуется. |

Нажмите **Save**. Если вы используете существующий проект с уже настроенными интеграциями, сохраните их параметры. [Инструкция Google по настройке Chat](https://developers.google.com/workspace/chat/configure-chat-api).

### 3. Настройте экран согласия Google

1. В [Google Auth Platform → Branding](https://console.cloud.google.com/auth/branding) нажмите **Get started**, если платформа ещё не настроена. Укажите название приложения, почту поддержки и контактную почту разработчика.
2. В [Audience](https://console.cloud.google.com/auth/audience) выберите **Internal**, если приложение предназначено для вашей организации и этот вариант доступен. При **External** со статусом **Testing** откройте **Test users → Add users** и добавьте адрес, с которым будете входить в чат.
3. В [Data Access](https://console.cloud.google.com/auth/scopes) нажмите **Add or remove scopes**. Выберите разрешения из списка ниже. Для ручного ввода используйте **Manually add scopes**, затем **Update → Save**.

<a id="oauth-scopes"></a>
#### OAuth scopes

Полный список из [GoogleAuthManager.swift](Services/GoogleAuthManager.swift). Он включает чтение и отправку сообщений, реакции, участников, статусы прочтения, контакты и профиль.

```text
https://www.googleapis.com/auth/chat.spaces.readonly
https://www.googleapis.com/auth/chat.spaces.pins
https://www.googleapis.com/auth/chat.messages.readonly
https://www.googleapis.com/auth/chat.messages.create
https://www.googleapis.com/auth/chat.messages
https://www.googleapis.com/auth/chat.spaces.create
https://www.googleapis.com/auth/contacts.readonly
https://www.googleapis.com/auth/userinfo.email
https://www.googleapis.com/auth/userinfo.profile
https://www.googleapis.com/auth/chat.memberships
https://www.googleapis.com/auth/chat.messages.reactions
https://www.googleapis.com/auth/chat.customemojis
https://www.googleapis.com/auth/directory.readonly
https://www.googleapis.com/auth/chat.users.readstate
```

[Справка Google по экрану согласия](https://developers.google.com/workspace/guides/configure-oauth-consent).

### 4. Настройте подпись и создайте OAuth Client ID

1. Откройте `GoogleChat.xcodeproj` из корня проекта. Выберите **TARGETS → GoogleChat → Signing & Capabilities**.
2. Выберите свою **Team** и подпись **Apple Development**. Скопируйте **Bundle Identifier**. По умолчанию это `khtulhu.GoogleChat`. Если идентификатор занят и вы его изменили, укажите тот же идентификатор в [GoogleChat.entitlements](GoogleChat.entitlements) после `$(AppIdentifierPrefix)` в группе Keychain.
3. Откройте [Google Auth Platform → Clients](https://console.cloud.google.com/auth/clients). Если подходящего клиента ещё нет, нажмите **Create client**. В поле **Application type** выберите **iOS**. Именно этот тип [Google предписывает для входа на macOS](https://developers.google.com/identity/sign-in/ios/start-integrating).
4. В **Name** укажите, например, `MacChat`. В **Bundle ID** вставьте точное значение из Xcode. Нажмите **Create** и скопируйте **Client ID** целиком, включая окончание `.apps.googleusercontent.com`. Секрет клиента и ключ сервисного аккаунта не нужны.

<a id="local-config"></a>
### 5. Запишите Client ID в проект / Local configuration

Из корня репозитория, где лежит `GoogleChat.xcodeproj`, выполните команду. Ключ `-n` сохраняет существующий файл.

```bash
cp -n GoogleChat/Config/GoogleChat.example.xcconfig GoogleChat/Config/GoogleChat.local.xcconfig
```

Откройте `GoogleChat/Config/GoogleChat.local.xcconfig`. Замените вымышленный фрагмент `1234567890-abc` в обеих строках на часть вашего Client ID до `.apps.googleusercontent.com`. Кавычки не нужны.

```xcconfig
GOOGLE_CLIENT_ID = 1234567890-abc.apps.googleusercontent.com
GOOGLE_REVERSED_CLIENT_ID = com.googleusercontent.apps.1234567890-abc
```

Во второй строке меняется порядок частей, разделённых точками. Сам фрагмент `1234567890-abc` остаётся прежним. [GoogleChat.xcconfig](Config/GoogleChat.xcconfig) автоматически подключает локальный файл для Debug и Release. Оставьте локальный файл вне Git.

### 6. Запустите приложение и проверьте его настройки

В Xcode выберите схему **GoogleChat**, устройство **My Mac**, дождитесь загрузки пакетов Swift Package Manager и нажмите **⌘R**. Для сохранения входа в Связке ключей нужна подписанная сборка.

Откройте **Настройки** сочетанием **⌘,**.

| Поле в приложении | Что указать |
| --- | --- |
| OAuth Client ID | Полное значение `GOOGLE_CLIENT_ID`. При первом запуске оно берётся из сборки. Ранее сохранённое в настройках значение имеет приоритет. |
| Reversed Client ID | Вычисляется автоматически. Сверьте с `GOOGLE_REVERSED_CLIENT_ID` в локальном файле. |
| Отображаемое имя | По желанию. Это локальное имя для ваших сообщений. |
| Поллинг → Синхронизация | Для первой проверки оставьте **Polling**. После успешного входа можно выбрать **Space Events**. |

Войдите в Google под разрешённым аккаунтом и подтвердите доступ. Проверьте, что появился список чатов, в открытом чате видны сообщения и после перезапуска вход сохранился. При необходимости разрешите уведомления в **Системные настройки macOS → Уведомления**.

| Режим | Открытый чат | Верхние 15 строк при недавней активности |
| --- | --- | --- |
| Polling | Каждые 5 секунд | Каждые 30 секунд |
| Space Events | Только изменения каждые 10 секунд | Раз в минуту |

В **Настройки → Поллинг** можно изменить количество активных строк, интервалы и возрастные пороги. При входе проверяются все чаты. Затем для фоновой проверки действует первое подходящее правило.

1. Последнее сообщение старше года — каждые 15 минут.
2. Последнее сообщение старше месяца — каждые 10 минут.
3. Чат в первых 15 строках — по таблице выше.
4. Чат ниже — каждые 5 минут.

Закреплённые чаты занимают места в начале списка. Поиск не меняет нумерацию. Открытый чат проверяется отдельно. Уведомление о новом сообщении в старом чате может задержаться до следующей проверки. Если выключить учёт позиции и даты, все фоновые чаты будут проверяться с одинаковым интервалом для выбранного режима.

Оба режима работают без собственного сервера. [Space Events](../docs/SPACE_EVENTS.md) использует метод [Google Chat API](https://developers.google.com/workspace/chat/api/reference/rest/v1/spaces.spaceEvents/list). [Push через Pub/Sub](../docs/GOOGLE_CHAT_PUSH.md) пока находится на стадии планирования.

### Закреплённые сообщения

Значок булавки в заголовке открывает список закреплений. Нажмите правой кнопкой на сообщение и выберите «Закрепить сообщение» или «Открепить сообщение». Действие меняет общий список в Google Chat. Для просмотра достаточно `chat.spaces.readonly`. Для изменения добавьте `https://www.googleapis.com/auth/chat.spaces.pins` в Data Access и повторно войдите в приложение, если входили до обновления.

В «Настройки → Поллинг → Закреплённые сообщения» можно выбрать срок кэша от 1 до 120 минут. По умолчанию список открытого чата обновляется раз в 10 минут. Стрелка обновления в списке запрашивает данные сразу.

### Если вход не работает

- **Google отказал в доступе.** Проверьте аккаунт в Test users для External / Testing. Если доступ блокирует организация, попросите администратора проверить разрешения OAuth-клиента в [API Controls](https://admin.google.com/ac/owl).
- **После входа браузер не возвращает в приложение.** Сверьте ID в Google Cloud, локальном файле и настройках. Схема возврата записывается в [Info.plist](Info.plist) при сборке. После смены ID пересоберите приложение и запустите его заново.
- **Вход сбрасывается после перезапуска.** Проверьте подпись и группу Keychain в шаге 4. Сборка с `CODE_SIGNING_ALLOWED=NO` подходит только для проверки компиляции.
- **Чаты или имена не загружаются.** Проверьте оба API в проекте, которому принадлежит OAuth-клиент. После изменения разрешений войдите в аккаунт заново.
- **Появилось предупреждение Space Events.** При ответах 400, 403 или 404 клиент автоматически возвращается к Polling. Проверьте доступ к Chat API и разрешения аккаунта.

## Privacy & Security

- OAuth tokens live in memory and the macOS keychain; they are **never stored in the repository**.
- The local archive (`~/Library/Application Support/Gogol Chat/Archive/`) stays on your machine unless you export it.
- The repository contains **no personal data or secrets** — real Client IDs live only in the ignored `GoogleChat.local.xcconfig`.

## Contributing

Contributions are welcome! If you have ideas for improvements or new features:

1.  Fork the repository.
2.  Create a new branch (`git checkout -b feature/AmazingFeature`).
3.  Commit your changes (`git commit -m 'Add some AmazingFeature'`).
4.  Push to the branch (`git push origin feature/AmazingFeature`).
5.  Open a Pull Request.

## License

Distributed under the MIT License. See `LICENSE` for more information.

## Acknowledgements

- Google for providing the Chat API.
- All contributors and users of this project.

---
**Disclaimer:**
**This software is provided "as is", without warranty of any kind.** The developers are not responsible for any data loss or other issues arising from its use. By using this software, you accept all risks associated with accessing your Google account. Use at your own risk.