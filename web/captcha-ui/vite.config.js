import { defineConfig } from 'vite';
import { resolve } from 'node:path';
export default defineConfig({define:{'process.env.NODE_ENV':JSON.stringify('production')},build:{lib:{entry:resolve(__dirname,'main.js'),formats:['iife'],name:'ClaraCaptcha',fileName:()=> 'clara-captcha.js'},outDir:resolve(__dirname,'../vendor'),emptyOutDir:false,minify:true}});
