FROM node:22-alpine

WORKDIR /app
ENV NODE_ENV=production \
    PORT=80

COPY package.json ./
RUN npm install --omit=dev --no-audit --no-fund

COPY src ./src

EXPOSE 80
CMD ["node", "src/server.js"]
