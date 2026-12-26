// fuckwisprflow.com: static files from ../website, plus /download/* from R2.
import { onRequest } from "../../website/functions/download/[[path]].js";

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    if (pathname.startsWith("/download/")) {
      let path;
      try {
        path = pathname.slice("/download/".length).split("/").map(decodeURIComponent);
      } catch {
        return new Response("Not found", { status: 404 });
      }
      return onRequest({ params: { path }, env, request });
    }
    return env.ASSETS.fetch(request);
  },
};
