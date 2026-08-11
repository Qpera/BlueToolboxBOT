#!/usr/bin/env bash
set -e

echo "=== Установка Telegram-бота подтверждения заявок ==="

APP_DIR="$HOME/confirm-bot"
mkdir -p "$APP_DIR"
cd "$APP_DIR"

if [ "$EUID" -ne 0 ]; then
  SUDO="sudo"
else
  SUDO=""
fi

# --- bot.py ---
cat > bot.py << 'PYEOF'
import logging
import os
from uuid import uuid4

from dotenv import load_dotenv
from telegram import (
    InlineKeyboardButton,
    InlineKeyboardMarkup,
    Update,
)
from telegram.ext import (
    Application,
    CallbackQueryHandler,
    CommandHandler,
    ContextTypes,
    MessageHandler,
    filters,
)

load_dotenv()

BOT_TOKEN = os.getenv("BOT_TOKEN")
ADMIN_CHAT_ID = os.getenv("ADMIN_CHAT_ID")  # можно несколько id через запятую
ADMIN_IDS = [int(x.strip()) for x in ADMIN_CHAT_ID.split(",") if x.strip()] if ADMIN_CHAT_ID else []

logging.basicConfig(
    format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
    level=logging.INFO,
)
logger = logging.getLogger(__name__)

# request_id -> {user_id, user_chat_id, file_type, file_id, caption, admin_messages, status}
PENDING: dict[str, dict] = {}


async def start(update: Update, context: ContextTypes.DEFAULT_TYPE):
    await update.message.reply_text(
        "Привет! Пришлите документ или скриншот, который нужно отправить на подтверждение."
    )


async def myid(update: Update, context: ContextTypes.DEFAULT_TYPE):
    """Помогает узнать chat_id, чтобы прописать себя в ADMIN_CHAT_ID."""
    await update.message.reply_text(f"Ваш chat_id: {update.effective_chat.id}")


async def handle_file(update: Update, context: ContextTypes.DEFAULT_TYPE):
    message = update.message
    if message.document:
        file_type = "document"
        file_id = message.document.file_id
    elif message.photo:
        file_type = "photo"
        file_id = message.photo[-1].file_id
    else:
        return

    request_id = str(uuid4())
    PENDING[request_id] = {
        "user_id": update.effective_user.id,
        "user_chat_id": update.effective_chat.id,
        "file_type": file_type,
        "file_id": file_id,
        "caption": message.caption or "",
        "admin_messages": {},
        "status": "draft",
    }

    keyboard = InlineKeyboardMarkup(
        [
            [
                InlineKeyboardButton("✅ Подтвердить", callback_data=f"user_confirm:{request_id}"),
                InlineKeyboardButton("❌ Отмена", callback_data=f"user_cancel:{request_id}"),
            ]
        ]
    )
    await message.reply_text(
        "Файл получен. Отправить его на подтверждение?", reply_markup=keyboard
    )


async def handle_user_choice(update: Update, context: ContextTypes.DEFAULT_TYPE):
    query = update.callback_query
    await query.answer()
    action, request_id = query.data.split(":", 1)
    req = PENDING.get(request_id)
    if not req:
        await query.edit_message_text("Заявка не найдена или уже обработана.")
        return

    if action == "user_cancel":
        await query.edit_message_text("Отменено.")
        del PENDING[request_id]
        return

    if action == "user_confirm":
        if not ADMIN_IDS:
            await query.edit_message_text(
                "Ошибка: администратор не настроен (переменная ADMIN_CHAT_ID в .env)."
            )
            return

        req["status"] = "pending_admin"
        await query.edit_message_text("Отправлено администратору. Ожидайте подтверждения.")

        admin_keyboard = InlineKeyboardMarkup(
            [
                [
                    InlineKeyboardButton("✅ Подтвердить", callback_data=f"admin_confirm:{request_id}"),
                    InlineKeyboardButton("❌ Отклонить", callback_data=f"admin_reject:{request_id}"),
                ]
            ]
        )
        caption = (
            f"Новая заявка от {query.from_user.full_name} (id {query.from_user.id})\n"
            f"{req['caption']}"
        ).strip()

        for admin_id in ADMIN_IDS:
            if req["file_type"] == "document":
                msg = await context.bot.send_document(
                    chat_id=admin_id,
                    document=req["file_id"],
                    caption=caption,
                    reply_markup=admin_keyboard,
                )
            else:
                msg = await context.bot.send_photo(
                    chat_id=admin_id,
                    photo=req["file_id"],
                    caption=caption,
                    reply_markup=admin_keyboard,
                )
            req["admin_messages"][admin_id] = msg.message_id


async def handle_admin_choice(update: Update, context: ContextTypes.DEFAULT_TYPE):
    query = update.callback_query
    await query.answer()
    action, request_id = query.data.split(":", 1)
    req = PENDING.get(request_id)

    if not req or req["status"] != "pending_admin":
        await query.edit_message_caption(caption="Заявка уже обработана.")
        return

    approved = action == "admin_confirm"
    req["status"] = "approved" if approved else "rejected"

    result_text = "✅ Подтверждено" if approved else "❌ Отклонено"
    for admin_id, message_id in req["admin_messages"].items():
        try:
            await context.bot.edit_message_caption(
                chat_id=admin_id,
                message_id=message_id,
                caption=f"{result_text}\nобработал: {query.from_user.full_name}",
            )
        except Exception:
            logger.exception("Не удалось обновить сообщение администратора")

    user_text = (
        "Ваша заявка подтверждена ✅" if approved else "Ваша заявка отклонена ❌"
    )
    await context.bot.send_message(chat_id=req["user_chat_id"], text=user_text)

    del PENDING[request_id]


def main():
    if not BOT_TOKEN:
        raise RuntimeError("Не задан BOT_TOKEN в переменных окружения (.env)")

    application = Application.builder().token(BOT_TOKEN).build()

    application.add_handler(CommandHandler("start", start))
    application.add_handler(CommandHandler("myid", myid))
    application.add_handler(MessageHandler(filters.Document.ALL | filters.PHOTO, handle_file))
    application.add_handler(CallbackQueryHandler(handle_user_choice, pattern="^user_"))
    application.add_handler(CallbackQueryHandler(handle_admin_choice, pattern="^admin_"))

    logger.info("Бот запущен")
    application.run_polling()


if __name__ == "__main__":
    main()
PYEOF

# --- requirements.txt ---
cat > requirements.txt << 'REQEOF'
python-telegram-bot==21.4
python-dotenv==1.0.1
REQEOF

# --- запросить токен и (опционально) admin id ---
echo ""
read -rp "Введите токен бота от @BotFather: " BOT_TOKEN
while [ -z "$BOT_TOKEN" ]; do
  read -rp "Токен не может быть пустым. Введите токен: " BOT_TOKEN
done

read -rp "Ваш chat_id администратора, если уже знаете (иначе просто нажмите Enter — настроите позже): " ADMIN_CHAT_ID

cat > .env << ENVEOF
BOT_TOKEN=$BOT_TOKEN
ADMIN_CHAT_ID=$ADMIN_CHAT_ID
ENVEOF

echo "Настройки сохранены в $APP_DIR/.env"

# --- python/venv ---
if ! command -v python3 &>/dev/null; then
  echo "python3 не найден, устанавливаю..."
  $SUDO apt-get update
  $SUDO apt-get install -y python3 python3-venv python3-pip
fi

python3 -m venv venv
./venv/bin/pip install --upgrade pip
./venv/bin/pip install -r requirements.txt

# --- systemd service ---
SERVICE_FILE=/etc/systemd/system/confirm-bot.service
CURRENT_USER=$(whoami)

$SUDO tee "$SERVICE_FILE" > /dev/null << SERVICEEOF
[Unit]
Description=Telegram confirm bot
After=network.target

[Service]
Type=simple
User=$CURRENT_USER
WorkingDirectory=$APP_DIR
ExecStart=$APP_DIR/venv/bin/python $APP_DIR/bot.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICEEOF

$SUDO systemctl daemon-reload
$SUDO systemctl enable confirm-bot
$SUDO systemctl restart confirm-bot

echo ""
echo "=== Готово! Бот запущен и работает в фоне (сервис: confirm-bot) ==="
echo ""
if [ -z "$ADMIN_CHAT_ID" ]; then
  echo "Осталось настроить администратора:"
  echo "1. Напишите боту /myid со своего telegram-аккаунта."
  echo "2. Впишите полученный chat_id в файл $APP_DIR/.env, переменная ADMIN_CHAT_ID."
  echo "3. Перезапустите бота: $SUDO systemctl restart confirm-bot"
  echo ""
fi
echo "Полезные команды:"
echo "  $SUDO systemctl status confirm-bot   - статус"
echo "  $SUDO journalctl -u confirm-bot -f   - логи в реальном времени"
echo "  $SUDO systemctl restart confirm-bot  - перезапуск после изменения .env"
