import { t } from "../i18n";

/** Stand-in until a page is ported from SwiftUI. */
export function PlaceholderPage() {
  return <div className="operation"><div className="panel"><p className="placeholder">{t("本页将在后续阶段迁入。")}</p></div></div>;
}
