// The pages for a signed-in browser: the start page (Ohana itself runs in the app), the account
// page the app opens for what needs the server's own site (passkeys, an email change or deleting the
// account confirmed with a passkey, a new password after a setup link), and the page links into a family open.

import type { FC } from "hono/jsx";
import type { AccountDeletion } from "@/lib/auth/account-deletion";
import type { PasskeyDto } from "@/lib/auth/passkey-management";
import { Card, ErrorText, Field, PasskeyIcon, type T } from "./layout";

export const HomePage: FC<{ t: T; name: string; serverUrl: string }> = ({ t, name, serverUrl }) => (
  <Card title={t("pages.home.title")} description={t("pages.home.signedInAs", { name })}>
    <p>{t("pages.home.useApp")}</p>
    <p class="server-url">
      <code>{serverUrl}</code>
    </p>
    <div class="actions">
      <a class="button primary" href="ohana://">
        {t("pages.openApp")}
      </a>
      <a class="button" href="/account">
        {t("pages.account.title")}
      </a>
      <form data-form="logout">
        <button type="submit" class="link">
          {t("pages.signOut")}
        </button>
      </form>
    </div>
  </Card>
);

export const OpenInAppPage: FC<{ t: T; link: string }> = ({ t, link }) => (
  <Card title={t("pages.open.title")} description={t("pages.open.description")}>
    <div class="actions">
      <a class="button primary" href={link}>
        {t("pages.openApp")}
      </a>
    </div>
  </Card>
);

function formatDate(d: Date | null, locale: string): string {
  return d ? d.toLocaleDateString(locale === "de" ? "de-DE" : "en-US", { year: "numeric", month: "short", day: "numeric" }) : "";
}

interface AccountPageProps {
  t: T;
  locale: string;
  email: string;
  name: string;
  hasPassword: boolean;
  canReset: boolean;
  passkeys: PasskeyDto[];
  /** What goes with the account, and how deleting it is confirmed. */
  deletion: AccountDeletion;
  /** The app's state when it opened the page: changes go back to the app. */
  state: string | null;
}

/** What the page's sections take: `Part<"email">` is `t` and the page's `email`. */
type Part<K extends keyof AccountPageProps> = FC<Pick<AccountPageProps, "t" | K>>;

const PasskeysPart: Part<"locale" | "passkeys"> = ({ t, locale, passkeys }) => (
  <section class="part">
    <h2>{t("pages.account.passkeys")}</h2>
    {passkeys.length === 0 ? (
      <p class="hint">{t("pages.account.noPasskeys")}</p>
    ) : (
      <ul class="list">
        {passkeys.map((p) => (
          <li>
            <span>{p.deviceName}</span>
            <span class="hint">{t("pages.account.addedOn", { date: formatDate(p.createdAt, locale) })}</span>
          </li>
        ))}
      </ul>
    )}
    <form data-form="add-passkey" data-done={t("pages.account.passkeyAdded")}>
      <ErrorText />
      <button type="submit" class="primary">
        <PasskeyIcon />
        {t("pages.account.addPasskey")}
      </button>
    </form>
  </section>
);

const EmailPart: Part<"email" | "hasPassword"> = ({ t, email, hasPassword }) => (
  <section class="part">
    <h2>{t("pages.account.email")}</h2>
    <p class="hint">{email}</p>
    <form data-form="email" data-has-password={hasPassword ? "1" : ""} data-done={t("pages.account.emailChanged")}>
      <Field label={t("pages.account.newEmail")} name="newEmail" type="email" autocomplete="email" required />
      {hasPassword && <Field label={t("pages.account.currentPassword")} name="currentPassword" type="password" autocomplete="current-password" />}
      <ErrorText />
      <button type="submit">
        {hasPassword ? (
          t("pages.account.changeEmail")
        ) : (
          <>
            <PasskeyIcon />
            {t("pages.account.changeEmailWithPasskey")}
          </>
        )}
      </button>
    </form>
  </section>
);

const PasswordPart: Part<"hasPassword" | "canReset"> = ({ t, hasPassword, canReset }) => (
  <section class="part">
    <h2>{t("pages.account.password")}</h2>
    <p class="hint">{hasPassword ? t("pages.account.passwordSet") : t("pages.account.noPassword")}</p>
    <form data-form="password" data-done={t("pages.account.passwordSaved")}>
      {hasPassword && !canReset && <Field label={t("pages.account.currentPassword")} name="currentPassword" type="password" autocomplete="current-password" />}
      <Field label={t("pages.account.newPassword")} name="newPassword" type="password" autocomplete="new-password" />
      <ErrorText />
      <button type="submit">{hasPassword ? t("pages.account.changePassword") : t("pages.account.setPassword")}</button>
    </form>
  </section>
);

const DeletionPart: Part<"deletion"> = ({ t, deletion }) => (
  <section class="part">
    <h2>{t("pages.account.delete")}</h2>
    {deletion.blocked ? (
      <p class="hint">{t("pages.account.deleteLastAdmin")}</p>
    ) : (
      <>
        <p class="hint">{t("pages.account.deleteInfo")}</p>
        {deletion.families.length > 0 && (
          <ul class="list">
            {deletion.families.map((f) => (
              <li>
                <span>{f.name}</span>
                <span class="hint">{t(f.deleted ? "pages.account.familyDeleted" : "pages.account.familyStays")}</span>
              </li>
            ))}
          </ul>
        )}
        <form data-form="delete-account" data-confirm={deletion.confirm}>
          {deletion.confirm === "password" && (
            <Field label={t("pages.account.currentPassword")} name="currentPassword" type="password" autocomplete="current-password" required />
          )}
          <ErrorText />
          <button type="submit" class="danger">
            {deletion.confirm === "password" ? (
              t("pages.account.delete")
            ) : (
              <>
                <PasskeyIcon />
                {t("pages.account.deleteWithPasskey")}
              </>
            )}
          </button>
        </form>
      </>
    )}
  </section>
);

/** Where to go from here: back to the app (or the start page), or signed out. */
const AccountActions: Part<"state"> = ({ t, state }) => (
  <div class="actions">
    {state ? (
      <a class="button primary" href={`ohana://account-callback?${new URLSearchParams({ state })}`}>
        {t("pages.account.backToApp")}
      </a>
    ) : (
      <a class="button" href="/">
        {t("pages.account.back")}
      </a>
    )}
    <form data-form="logout">
      <button type="submit" class="link">
        {t("pages.signOut")}
      </button>
    </form>
  </div>
);

export const AccountPage: FC<AccountPageProps> = ({ t, locale, email, name, hasPassword, canReset, passkeys, deletion, state }) => (
  <Card wide title={t("pages.account.title")} description={t("pages.home.signedInAs", { name: name || email })}>
    <div data-account data-state={state ?? ""}>
      <PasskeysPart t={t} locale={locale} passkeys={passkeys} />
      <EmailPart t={t} email={email} hasPassword={hasPassword} />
      <PasswordPart t={t} hasPassword={hasPassword} canReset={canReset} />
      <DeletionPart t={t} deletion={deletion} />
      <p class="notice" data-notice role="status" hidden></p>
      <AccountActions t={t} state={state} />
    </div>
  </Card>
);
