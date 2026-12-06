import type { CoreStatus } from "../core";
import type { Derived } from "../status";

/** Every page receives the same props from the shell. */
export interface PageProps { status: CoreStatus; derived: Derived }
