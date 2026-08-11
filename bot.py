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
ADMIN_IDS = [int(x.strip()) for x in ADMIN_CHAT_ID.split(",")] if ADMIN_CHAT_ID else []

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
                "Ошибка: администратор не настроен (переменная ADMIN_CHAT_ID)."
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
