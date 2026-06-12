/** @type {import('tailwindcss').Config} */
export default {
  content: ["./index.html", "./src/**/*.{js,ts,jsx,tsx}"],
  theme: {
    extend: {
      colors: {
        unichain: {
          50: "#f0f7ff",
          100: "#ddeeff",
          400: "#4d9eff",
          500: "#1a7aff",
          600: "#0060d4",
          700: "#004ba3",
          900: "#00264d",
        },
      },
    },
  },
  plugins: [],
};