import deferredCatalog from "./locales/en.json?raw";
import { catalogs } from "./translate";

catalogs.en = {
	...catalogs.en,
	spaceEditor: {
		...(catalogs.en.spaceEditor as Record<string, unknown>),
		...JSON.parse(deferredCatalog).spaceEditor,
	},
};
