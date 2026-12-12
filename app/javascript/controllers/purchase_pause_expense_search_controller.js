import { Controller } from "@hotwired/stimulus";
import replaceUrl from "utils/replace_url";

// Old bookmarks can still open a filtered list. Keep the term out of the
// current history entry once the results have been rendered.
export default class extends Controller {
  connect() {
    const url = new URL(window.location.href);
    if (!url.searchParams.has("q")) return;

    url.searchParams.delete("q");
    replaceUrl(url);
  }
}
