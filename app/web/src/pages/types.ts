import type { CoreStatus } from "../core";
import type { Derived } from "../status";
import type { Page } from "../shell/Sidebar";

/** Every page receives the same props from the shell. */
export interface PageProps { status: CoreStatus; derived: Derived; onNavigate?: (page: Page) => void }
