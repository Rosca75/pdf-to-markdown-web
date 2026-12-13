import "./styles.css";
import { httpApi } from "./api";
import { mount } from "./app";

const root = document.getElementById("app");
if (!root) throw new Error("Missing #app element");

httpApi
  .me()
  .then((me) => mount(root, { api: httpApi, me }))
  .catch((e) => {
    root.textContent = `PDF2MD could not start: ${e instanceof Error ? e.message : String(e)}`;
  });
