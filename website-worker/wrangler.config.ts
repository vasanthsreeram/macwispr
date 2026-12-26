import { defineWranglerConfig } from "wrangler/experimental-config";

export default defineWranglerConfig(({ mode }) => ({
	assetsDirectory: mode === "macwispr" ? "../website-macwispr" : "../website",
}));
