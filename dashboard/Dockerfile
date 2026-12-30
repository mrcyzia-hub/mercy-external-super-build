FROM node:22-alpine
WORKDIR /app
COPY package.json server.js ./
COPY public ./public
ENV PORT=8787
EXPOSE 8787
VOLUME /app/data
CMD ["node", "server.js"]
